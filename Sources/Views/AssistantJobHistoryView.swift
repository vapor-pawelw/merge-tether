import SwiftUI

struct AssistantJobHistoryView: View {
    let monitor: TodoMonitorService
    var work: AssistantAutomationRunner.MergeRequestWork? = nil
    var embedded = false

    private var handoffs: [AssistantAutomationRunner.Handoff] {
        monitor.visibleServices.flatMap(\.assistantHandoffs).filter { work == nil || $0.key.work == work }
            .sorted { $0.createdAt > $1.createdAt }
    }

    var body: some View {
        if embedded {
            content
        } else {
            ScrollView { content.padding(20) }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(.AssistantJobs.assistantJobsTitle).font(.headline)
            Text(.AssistantJobs.assistantJobsExplanation).font(.caption).foregroundStyle(.secondary)
            ForEach(monitor.visibleServices, id: \.provider) { owner in
                if let error = owner.assistantJobActionError {
                    Text(verbatim: error).font(.caption).foregroundStyle(.orange)
                }
            }
            if handoffs.isEmpty {
                Text(.AssistantJobs.assistantJobsEmpty).foregroundStyle(.secondary).padding(.vertical, 16)
            } else {
                ForEach(handoffs) { handoff in
                    if let owner = monitor.visibleServices.first(where: { $0.glab.resolvedHost == handoff.key.work.host }) {
                        AssistantJobRow(handoff: handoff, monitor: owner)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct AssistantJobRow: View {
    let handoff: AssistantAutomationRunner.Handoff
    let monitor: TodoMonitorService
    var readOnly = false
    private var finished: Bool {
        let target = handoff.key.automationTarget
        return readOnly || MergeRequestFinishedState(monitor.settings.mrLifecycleLedger.request(for: target)
            ?? monitor.currentRequest(for: handoff)) != nil
    }
    @State private var isRetrying = false
    @State private var promptExpanded = false
    @State private var transcriptExpanded = false
    @State private var retryError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: handoff.title).font(.subheadline.weight(.semibold))
                    HStack(spacing: 8) {
                        Text(handoff.key.assistant.displayName)
                        Text(handoff.createdAt, style: .relative)
                    }
                    .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 12)
                if !finished, handoff.execution?.state.isActive == true {
                    MRActionEffectIcon(effect: .agent, assistant: handoff.key.assistant)
                    ProgressView().controlSize(.small)
                }
                Text(stateLabel).font(.caption.weight(.medium))
                if AssistantRunReclamation.hasCheckout(for: handoff) {
                    BoardActionsMenu {
                        MRRunFileMenuItems(monitor: monitor, work: handoff.key.work, runID: handoff.id)
                    }
                }
            }
            DisclosureGroup(isExpanded: $promptExpanded) {
                if promptExpanded {
                    Text(verbatim: GlabService.redactWorkflowEvidence(handoff.prompt))
                        .font(.caption.monospaced()).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } label: { Text(.AssistantJobs.assistantJobsPrompt) }
            if let execution = handoff.execution {
                if execution.state == .interrupted || execution.state == .cancelled {
                    Text(.AssistantJobs.assistantJobsInterruptedHelp).font(.caption).foregroundStyle(.secondary)
                }
                if let blocker = execution.attentionExplanation {
                    Text(verbatim: blocker).foregroundStyle(.orange).textSelection(.enabled)
                }
                if let summary = execution.summary, summary != execution.attentionExplanation {
                    Text(verbatim: GlabService.redactWorkflowEvidence(summary)).textSelection(.enabled)
                }
                if let error = execution.errorExplanation, error != execution.attentionExplanation {
                    Text(verbatim: GlabService.redactWorkflowEvidence(error)).foregroundStyle(.orange).textSelection(.enabled)
                }
                let effects = execution.remoteEffects ?? []
                if !effects.isEmpty || execution.sourceHeadChange != nil {
                    VStack(alignment: .leading, spacing: 4) {
                        Label {
                            Text(.AssistantJobs.assistantJobsAuditHeading)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle")
                        }
                        ForEach(effects) { effect in
                            Text(effect.title)
                        }
                        if let change = execution.sourceHeadChange {
                            Text(.AssistantJobs.assistantJobsAuditHeadTransition(change.previousSHA, change.currentSHA))
                                .textSelection(.enabled)
                            if let previous = change.previousObservation {
                                Text(.AssistantJobs.assistantJobsAuditHeadPreviousObservation(
                                    previous.formatted(date: .abbreviated, time: .standard)))
                            }
                            Text(.AssistantJobs.assistantJobsAuditHeadCurrentObservation(
                                change.currentObservation.formatted(date: .abbreviated, time: .standard)))
                            if let actor = change.pushActorID {
                                Text(.AssistantJobs.assistantJobsAuditHeadActor(String(actor)))
                            } else {
                                Text(.AssistantJobs.assistantJobsAuditHeadActorUnknown)
                            }
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(effects.isEmpty ? Color.secondary : Color.orange)
                }
                if let output = execution.output, !output.isEmpty {
                    DisclosureGroup(isExpanded: $transcriptExpanded) {
                        if transcriptExpanded {
                            Text(verbatim: GlabService.redactWorkflowEvidence(output)).font(.caption.monospaced()).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    } label: { Text(.AssistantJobs.assistantJobsTranscript) }
                }
            }
            if let retryError {
                Text(verbatim: GlabService.redactWorkflowEvidence(retryError)).foregroundStyle(.orange).textSelection(.enabled)
            }
            if !finished { AssistantJobPreflightNotice(jobID: handoff.id, monitor: monitor) }
            HStack {
                if let execution = handoff.execution {
                    if !finished, execution.state.isActive {
                        Button(role: .destructive) { monitor.cancelAssistantJob(handoff.id) } label: {
                            Text(.AssistantJobs.assistantJobsStop)
                        }
                    } else if PipelineJobReconciliation.isObsolete(handoff, request: monitor.currentRequest(for: handoff)) {
                        Text(.MRFreshness.mrFreshnessHistoricalRun).font(.caption).foregroundStyle(.secondary)
                    } else if handoff.pausedForBusinessDecision {
                        let pending = monitor.settings.pendingBusinessNotes(for: handoff.key.automationTarget)
                        let historical = pending.isDisjoint(with: execution.businessDecisionNoteIDs ?? [])
                        Text(historical ? .MRFreshness.mrFreshnessHistoricalRun : .BusinessDecisions.decisionOnMac)
                            .font(.caption).foregroundStyle(.secondary)
                    } else if !finished, execution.state != .succeeded, execution.state != .feedbackResolved, !handoff.isObsoleteReminder {
                        let recovery = monitor.recoverySuggestion(for: handoff)
                        let cta: MRActionCTA = recovery == nil ? .retryRun : .viewRunRecovery
                        Button {
                            guard !isRetrying, !AssistantAutomationRunner.isWorking(on: handoff.key.work) else { return }
                            guard let choice = confirmAssistantRetry(handoff, monitor: monitor,
                                title: .AssistantJobs.assistantJobsRetry) else { return }
                            isRetrying = true
                            retryError = nil
                            Task {
                                defer { isRetrying = false }
                                await monitor.retryAssistantJob(handoff.id, recovery: choice.recovery)
                                retryError = monitor.assistantJobActionError
                            }
                        } label: {
                            MRActionLabel(title: recovery?.actionTitle ?? .AssistantJobs.assistantJobsRetry, cta: cta, working: isRetrying)
                        }
                        .mrActionHelp(cta)
                        .environment(\.codingProviderGlyph, handoff.key.assistant.glyph)
                        .disabled(isRetrying
                                  || AssistantAutomationRunner.isWorking(on: handoff.key.work))
                    }
                    if let path = execution.workingDirectory {
                        Button {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                        } label: { Text(.AssistantJobs.assistantJobsFiles) }
                    }
                }
                Button { AssistantAutomationRunner.copyPrompt(handoff.prompt) } label: {
                    Text(.AssistantJobs.assistantJobsCopy)
                }
            }
            .controlSize(.small)
        }
        .font(.callout)
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
    }

    private var stateLabel: LocalizedStringResource {
        handoff.execution?.statusTitle ?? .AssistantJobs.assistantJobsStatusUnavailable
    }
}
