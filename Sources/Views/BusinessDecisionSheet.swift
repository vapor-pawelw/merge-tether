import SwiftUI
import MergeTetherRemote

struct BusinessDecisionSheet<Record: BusinessDecisionEditing>: View {
    enum Step { case choice, answer }

    let requestOptions: (@MainActor () async throws -> Record)?
    let submit: @MainActor (Record, BusinessDecision.Selection, BusinessDecision.Confirmation?) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var record: Record
    @State private var selection: BusinessDecision.Selection
    @State private var step: Step
    @FocusState private var writing: Bool
    #if os(iOS)
    @ScaledMetric(relativeTo: .body) private var minimumOptionWidth: CGFloat = 260
    #else
    private let minimumOptionWidth: CGFloat = 312
    #endif
    @State private var expanded: Bool
    @State private var activity: BusinessDecision.Activity?
    @State private var comparing = false
    @State private var saving = false
    @State private var error: BusinessDecision.SubmissionError?

    init(record: Record, selection: BusinessDecision.Selection? = nil, step: Step = .choice, expanded: Bool = false,
         activity: BusinessDecision.Activity? = nil,
         requestOptions: (@MainActor () async throws -> Record)? = nil,
         submit: @escaping @MainActor (Record, BusinessDecision.Selection, BusinessDecision.Confirmation?) async throws -> Void) {
        self.requestOptions = requestOptions
        _activity = State(initialValue: activity)
        self.submit = submit
        _record = State(initialValue: record)
        _selection = State(initialValue: selection ?? record.savedSelection)
        _step = State(initialValue: step)
        _expanded = State(initialValue: expanded || record.needsComparison && !record.hasPreviousQuestionOnly)
    }

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geometry in
                ScrollView {
                    VStack(alignment: .leading, spacing: 17) {
                        if activity != nil {
                            restartWarning
                        } else if let business = record.question.business {
                            if step == .answer {
                                answerStep(business)
                            } else {
                                header
                                comparison(business, wide: geometry.size.width >= 2 * minimumOptionWidth + 56)
                            }
                            nextSteps(business)
                        } else { header }
                        if activity == nil { evidence }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(22)
                }
                .id(step)
                .id(activity?.id)
                .id(record.id)
                #if os(iOS)
                .scrollDismissesKeyboard(.interactively)
                #endif
            }
            Divider()
            if let activity {
                restartFooter(activity)
            } else {
                footer
            }
        }
        .disabled(saving)
        .interactiveDismissDisabled(saving)
        .overlay { if saving { ProgressView().controlSize(.large) } }
        #if os(macOS)
        .frame(minWidth: 380, idealWidth: 808, minHeight: 420, idealHeight: activity == nil ? 764 : 440)
        #else
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        #endif
        .onChange(of: selection) { if error != .stale { error = nil } }
        .task(id: comparing) {
            guard comparing, let requestOptions else { return }
            defer { comparing = false }
            do {
                record = try await requestOptions()
                expanded = false
            } catch let failure as BusinessDecision.SubmissionError {
                error = failure
            } catch is CancellationError {
                if !Task.isCancelled { error = .stale }
            } catch {
                self.error = .comparisonUnavailable
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 11) {
            heading
            Text(verbatim: record.currentQuestion.question)
                .font(.title.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            Text(verbatim: record.currentQuestion.context)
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
                        change.previousSource != record.excerpt ? change.previousSource : nil,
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
        let label = BusinessDecisionHeading(pending: record.isPending)
        return ViewThatFits(in: .horizontal) {
            HStack { label; Spacer(); requestLink }
            VStack(alignment: .leading, spacing: 6) { label; requestLink }
        }
    }

    private var requestLink: some View {
        Link(destination: record.requestURL) {
            Label {
                Text(verbatim: record.requestLabel)
                    .lineLimit(1).truncationMode(.middle)
            } icon: { Image(systemName: "arrow.up.right.square") }
        }
        .font(.subheadline)
    }

    @ViewBuilder private func comparison(_ decision: BusinessDecision, wide: Bool) -> some View {
        let options = decision.availableOptions
        VStack(alignment: .leading, spacing: 10) {
            if options.isEmpty {
                writtenDecision(decision)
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
                alternativeAnswer
            }
        }
    }

    @ViewBuilder private func writtenDecision(_ decision: BusinessDecision) -> some View {
        if let suggestion = decision.singleSuggestion {
            BusinessOptionDetails(option: suggestion)
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 12))
        } else if !record.hasPreviousQuestionOnly {
            Text(.BusinessDecisions.decisionIncomplete).foregroundStyle(.secondary)
        }
        if comparing {
            HStack {
                ProgressView().controlSize(.small)
                Text(.BusinessDecisions.decisionComparing)
            }
        } else if requestOptions != nil, record.needsComparison, record.canVerify, record.answer == nil {
            Button(.BusinessDecisions.decisionRequestOptions) {
                error = nil
                comparing = true
            }
            .disabled(!selection.text.isEmpty || error == .stale)
        }
        writtenAnswer.disabled(comparing)
    }

    private var writtenAnswer: some View {
        answerField(Text(.BusinessDecisions.decisionWritten), prompt: .BusinessDecisions.decisionCustomPrompt)
    }

    private var alternativeAnswer: some View {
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
    }

    private var needsAnswerStep: Bool {
        guard step == .choice, let business = record.question.business, !business.availableOptions.isEmpty else { return false }
        return selection.choice == .custom || selection.option(in: business)?.followUpQuestion != nil
    }

    private func answerStep(_ decision: BusinessDecision) -> some View {
        VStack(alignment: .leading, spacing: 15) {
            heading
            if let option = selection.option(in: decision), let question = option.followUpQuestion {
                answerField(Text(verbatim: question), prompt: .BusinessDecisions.decisionInputPrompt)
                fact(.BusinessDecisions.decisionYourChoice, option.title)
                Text(verbatim: option.outcome)
            } else {
                answerField(Text(verbatim: record.question.question), prompt: .BusinessDecisions.decisionCustomPrompt)
            }
        }
    }

    private var selectionLabel: some View {
        Text(.BusinessDecisions.decisionSelected).font(.caption.weight(.semibold)).foregroundStyle(.tint)
    }

    private func answerField(_ label: Text, prompt: LocalizedStringResource) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            label.font(step == .answer ? .title2 : .body).fontWeight(.semibold)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            TextField(text: $selection.text, prompt: Text(prompt), axis: .vertical) { label }
                .labelsHidden().textFieldStyle(.roundedBorder)
                .lineLimit(step == .answer ? 3...8 : 2...5)
                .accessibilityLabel(label)
                .focused($writing)
                .onAppear { if step == .answer { writing = true } }
            if selection.text.count > BusinessDecision.Selection.maximumLength {
                Text(.BusinessDecisions.decisionLimit(BusinessDecision.Selection.maximumLength))
                    .foregroundStyle(.red)
            }
        }
    }

    private func nextSteps(_ decision: BusinessDecision) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(.BusinessDecisions.decisionNext).font(.headline).accessibilityAddTraits(.isHeader)
            if needsAnswerStep {
                Text(.BusinessDecisions.decisionNextHint)
            } else if !record.isContextOnly, let option = selection.option(in: decision) {
                Text(verbatim: option.nextStep)
            }
            if record.isContextOnly {
                Text(.BusinessDecisions.decisionHistoryEdit)
            } else {
                Text(.BusinessDecisions.decisionVerify)
                Text(.BusinessDecisions.decisionPrivacy).font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10))
    }

    private var evidence: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 10) {
                if let url = record.requestURL.reviewNoteURL(record.noteID) {
                    Link(destination: url) {
                        Label { Text(.BusinessDecisions.decisionSource) } icon: { Image(systemName: "arrow.up.right.square") }
                    }
                }
                Text(verbatim: record.excerpt)
                if record.hasPreviousQuestionOnly {
                    fact(.BusinessDecisions.decisionPrevious, record.question.question)
                    Text(verbatim: record.question.context)
                }
                fact(.BusinessDecisions.decisionCriterion, record.question.business?.requirement ?? "")
                fact(.BusinessDecisions.decisionBeforeMR, record.question.business?.baselineOutcome ?? "")
                fact(.BusinessDecisions.decisionRuleAuthority, record.question.business?.ruleAuthority ?? "")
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
        } label: {
            Text(record.hasPreviousQuestionOnly ? .BusinessDecisions.decisionPriorEvidence : .BusinessDecisions.decisionEvidence)
                .fontWeight(.medium)
        }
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
            } else if !record.canVerify {
                Text(.BusinessDecisions.decisionNoBase).foregroundStyle(.secondary)
            } else if step == .answer, selection.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(.BusinessDecisions.decisionAnswerRequired).foregroundStyle(.secondary)
            } else if !needsAnswerStep, let answer = record.answer, let business = record.question.business,
                      selection.answer(for: business) == answer {
                Text(.BusinessDecisions.decisionUnchanged).foregroundStyle(.secondary)
            }
            ViewThatFits(in: .horizontal) {
                HStack { backButton; Spacer(); buttons }
                HStack {
                    backButton
                    Spacer()
                    VStack(alignment: .trailing) { buttons }
                }
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
    }

    @ViewBuilder private var backButton: some View {
        if step == .answer {
            Button(.BusinessDecisions.decisionBack) {
                writing = false
                if error != .stale { error = nil }
                step = .choice
            }
            .keyboardShortcut("[", modifiers: .command)
        }
    }

    @ViewBuilder private var buttons: some View {
        Button(record.isPending ? .BusinessDecisions.decisionDefer : .BusinessDecisions.decisionCancel,
               role: .cancel) { dismiss() }
            .keyboardShortcut(.cancelAction)
        if needsAnswerStep {
            Button(.BusinessDecisions.decisionContinue) {
                step = .answer
            }
            .buttonStyle(.borderedProminent)
            .disabled(comparing || error == .stale)
        } else {
            saveButton
        }
    }

    private var saveButton: some View {
        Button(record.isContextOnly ? .BusinessDecisions.decisionSaveChanges : .BusinessDecisions.decisionSave) {
            save()
        }
        .buttonStyle(.borderedProminent)
        .disabled(comparing || error == .stale || record.newAnswer(for: selection) == nil)
    }

    private func save(_ confirmation: BusinessDecision.Confirmation? = nil) {
        guard !saving, !comparing, record.newAnswer(for: selection) != nil else { return }
        saving = true
        error = nil
        Task { @MainActor in
            defer { saving = false }
            do {
                try await submit(record, selection, confirmation)
                dismiss()
            } catch let current as BusinessDecision.Activity {
                writing = false
                activity = current
            } catch let failure as BusinessDecision.SubmissionError {
                activity = nil
                error = failure
            } catch {
                activity = nil
                self.error = .unavailable
            }
        }
    }

    private var restartWarning: some View {
        VStack(alignment: .leading, spacing: 15) {
            heading
            Label {
                Text(.BusinessDecisions.decisionRestartTitle)
                    .font(.title2.bold()).accessibilityAddTraits(.isHeader)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            Text(.BusinessDecisions.decisionRestartHint)
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: record.currentQuestion.question).font(.headline)
                if let option = record.question.business.flatMap({ selection.option(in: $0) }) {
                    Text(verbatim: option.title)
                }
                if let answer = record.newAnswer(for: selection)?.detail {
                    Text(verbatim: answer)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 10))
            Text(.BusinessDecisions.decisionRestartEffects).foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func restartFooter(_ activity: BusinessDecision.Activity) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack { restartButtons(activity, horizontal: true) }
            VStack(alignment: .trailing, spacing: 12) { restartButtons(activity, horizontal: false) }
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
    }

    @ViewBuilder private func restartButtons(_ activity: BusinessDecision.Activity, horizontal: Bool) -> some View {
        Button(.BusinessDecisions.decisionBack, role: .cancel) { self.activity = nil }
            .keyboardShortcut(.cancelAction)
        if horizontal { Spacer(minLength: 8) }
        Button(.BusinessDecisions.decisionSaveOnly) { save(.init(activity: activity, restart: false)) }
        Button(.BusinessDecisions.decisionSaveRestart) { save(.init(activity: activity, restart: true)) }
            .buttonStyle(.borderedProminent)
    }

    private func errorMessage(_ issue: BusinessDecision.SubmissionError) -> Text {
        switch issue {
        case .incomplete: Text(.BusinessDecisions.decisionInvalid)
        case .noOptions: Text(.BusinessDecisions.decisionNoOptions)
        case .comparisonUnavailable: Text(.BusinessDecisions.decisionUnavailable)
        case .busy: Text(.BusinessDecisions.decisionBusy)
        case .stale: Text(.BusinessDecisions.decisionStale)
        case .unavailable: Text(.BusinessDecisions.decisionStoreFailed)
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

    private var optionBackground: Color {
        #if os(macOS)
        Color(nsColor: .controlBackgroundColor)
        #else
        Color(uiColor: .secondarySystemBackground)
        #endif
    }

    var body: some View {
        Button(action: choose) {
            BusinessOptionDetails(option: option, index: index, selected: selected)
                .padding(14)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(selected ? Color.accentColor.opacity(0.08) : optionBackground,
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
}

private struct BusinessOptionDetails: View {
    let option: BusinessDecision.Option
    var index: Int?
    var selected = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                if index != nil { ChoiceIndicator(selected: selected) }
                title.font(.headline).fixedSize(horizontal: false, vertical: true)
                if selected {
                    Spacer(minLength: 0)
                    Text(.BusinessDecisions.decisionSelected)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tint)
                        .fixedSize()
                }
            }
            field(.BusinessDecisions.decisionCustomer, option.outcome)
            field(.BusinessDecisions.decisionTradeOff, option.tradeOff)
            field(.BusinessDecisions.decisionScope, option.scope)
            if let reason = option.recommendation {
                Divider()
                Label { Text(verbatim: reason).fixedSize(horizontal: false, vertical: true) } icon: {
                    Image(systemName: "lightbulb")
                }
            }
            if let question = option.followUpQuestion {
                Divider()
                if index == nil {
                    Text(verbatim: question).fontWeight(.medium)
                } else {
                    Label { Text(.BusinessDecisions.decisionFollowUp).fontWeight(.semibold) } icon: {
                        Image(systemName: "questionmark.circle")
                    }
                    .font(.subheadline)
                    .help(Text(verbatim: question))
                    .accessibilityHint(Text(verbatim: question))
                }
            }
        }
    }

    private var title: Text {
        let prefix = index.map { "\(String(UnicodeScalar(65 + $0)!)). " } ?? ""
        let title = prefix + option.title
        return option.recommendation == nil ? Text(verbatim: title) : Text(.BusinessDecisions.decisionRecommended(title))
    }

    private func field(_ label: LocalizedStringResource, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.subheadline.weight(.medium)).foregroundStyle(.primary.opacity(0.7))
            Text(verbatim: text).fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct BusinessDecisionHeading: View {
    let pending: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Label {
            Text(pending ? .BusinessDecisions.decisionRequired : .BusinessDecisions.decisionSaved)
        } icon: {
            Image(systemName: pending ? "arrow.triangle.branch" : "checkmark.circle.fill")
        }
        .foregroundStyle(pending ? (scheme == .dark ? Color.yellow : Color(red: 0.53, green: 0.28, blue: 0.03)) : Color.primary)
        .font(.headline)
        .accessibilityAddTraits(.isHeader)
    }
}
