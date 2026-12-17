import AppKit
import MergeTetherRemote
import SwiftUI
import Testing
@testable import MergeTether

@MainActor
struct BusinessDecisionPresentationTests {
    @Test(arguments: ["en", "pl"])
    func privateComparisonIsReadOnlyAndMatchesTheCardPhoneAndAgentAnswer(_ language: String) async throws {
        // given
        let domain = "BusinessDecisionPresentationTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let settings = SettingsManager(defaults: defaults)
        settings.automation.applyPreset(.full, for: .codex)
        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        let host = "gitlab.example.test"
        let target = MRAutomationScope.Target.mergeRequest(host: host, username: "author", projectID: 7, iid: 42)
        let glab = gitlab.service(host: host, username: "author")
        glab.authStatus = .authenticated
        settings.gitLabEnabled = true
        settings.glabPath = glab.glabPath
        settings.resolvedHost = host
        let title = language == "pl" ? "Potwierdzenia przedłużenia wypożyczeń" : "Library renewal receipts"
        let noteText = language == "pl" ? "Sprawdźmy dostęp gości do kiosku." : "Check guest access at the kiosk."
        let sha = String(repeating: "a", count: 40)
        let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data("""
            {"project_id":7,"iid":42,"author":{"id":1,"username":"author","name":"Author"},"title":"\(title)","labels":[],
             "web_url":"https://gitlab.example.test/library/reading-room/-/merge_requests/42","state":"opened","draft":false,
             "source_branch":"receipts","target_branch":"main","sha":"\(sha)","source_project_id":7,"target_project_id":7,
             "diff_refs":{"head_sha":"\(sha)","base_sha":"\(String(repeating: "b", count: 40))"},
             "detailed_merge_status":"discussions_not_resolved","blocking_discussions_resolved":false}
            """.utf8))
        let threads = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: Data("""
            [{"id":"kiosk","notes":[{"id":10,"system":false,"author":{"id":7,"username":"reviewer"},
            "body":"\(noteText)","resolvable":true,"resolved":false}]}]
            """.utf8))
        try #require(settings.bindAuthenticatedAccount(.init(host: host, username: "author", userID: 1)))
        settings.mrLifecycleLedger.record(request, for: target)
        try #require(settings.save())
        try #require(settings.saveAgentContext("Internal instruction for the library.", for: target))
        let question = try question(in: language)
        let business = try #require(question.business)
        let assessment = ReReviewAssessment(notes: [.init(noteID: 10, state: .uncertain,
            reason: business.consequence, manualDecision: question)])
        _ = try settings.reconcileBusinessDecisions(assessment, for: target, request: request, discussions: threads)
        let assistants = AssistantDependencyMonitor(probe: { _ in .ready(URL(fileURLWithPath: "/in-memory/assistant")) })
        assistants.refresh([.codex])
        let deadline = ContinuousClock.now + .seconds(3)
        while assistants.isChecking, ContinuousClock.now < deadline { await Task.yield() }
        try #require(!assistants.isChecking)
        // The sheet test drives the run loop. Keep unrelated startup account probes out of it.
        let monitor = TodoMonitorService(settings: settings, glab: glab, assistantDependencies: assistants, managed: true)
        try #require(glab.confirmAuthenticatedAccount(.init(host: host, username: "author", userID: 1),
            revision: glab.accountRevision))
        let account = try #require(glab.boardAccount)
        settings.boardSourcesByAccount[account.id] = .all
        defer { monitor.stopTimer() }
        var item = MergeRequestAttentionMonitor.Item(id: .init(projectID: 7, iid: 42), title: title, url: request.webURL)
        item.mergeRequest = request
        item.isAuthored = true
        item.feedback = threads.flatMap(\.notes)
        let fingerprint = try #require(ReviewVerdict.fingerprint(threads))
        item.observedDiscussionFingerprint = fingerprint
        item.authorFeedbackStatus = .init(head: sha, fingerprint: fingerprint,
            semanticContextFingerprint: request.semanticContextFingerprint, phase: .complete,
            findings: [.init(id: 10, discussionID: "kiosk", reviewerID: 7, reviewerUsername: "reviewer",
                state: .needsVerification, reason: business.consequence, waitingForReviewers: [],
                sourceNoteID: 10, manualDecision: question)])
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: nil, intents: [],
            attentionPresentation: .init(evidence: item, humanActionRequired: true, verifiesFeedback: false))
        let presentation = BusinessDecisionPresentation(row: row, monitor: monitor)
        let record = try #require(presentation.primary)
        let original = (defaults.persistentDomain(forName: domain) ?? [:]) as NSDictionary
        // when
        let card = try #require(monitor.agentQuestionContext().cards.first { $0.url == request.webURL })
        let board = RemoteBoardAdapter.board(monitor: monitor, session: UUID(), account: "author@\(host)")
        let phone = try #require(board.lanes.flatMap(\.cards).first { $0.url == request.webURL })
        var details = RemoteMRDetails(checkedAt: .now)
        RemoteMRDetailSupplement.append(to: &details, row: row, monitor: monitor, usage: nil, gitLabHistory: .init())
        let view = BusinessDecisionSheet(record: record) { _, _, _ in Issue.record("Opening a sheet submitted a choice") }
        let hostView = NSHostingView(rootView: view.frame(width: 440, height: 610))
        // then
        #expect(hostView.fittingSize.height > 0)
        #expect(presentation.pending.count == 1)
        #expect(record.actionLabel == .BusinessDecisions.decisionCompare)
        #expect(presentation.replaces(MRHumanAction(row: row, assistantReady: false)))
        #expect(card.businessQuestions?.first?.question == question.question)
        #expect(card.businessQuestions?.first?.options == business.options)
        #expect(card.businessQuestions?.first?.consequence == business.consequence)
        #expect(card.businessQuestions?.first?.whereToChoose == String(localized: .BusinessDecisions.decisionOnMac))
        #expect(phone.presentation?.status == String(localized: .BusinessDecisions.decisionRequired))
        #expect(phone.presentation?.nextStep?.contains(business.consequence) == true)
        #expect(!phone.actions.contains { $0.kind == .retryJob || $0.kind == .prepare || $0.kind == .merge })
        #expect(!String(decoding: try JSONEncoder().encode(card), as: UTF8.self).contains("Internal instruction"))
        #expect(details.feedback.contains { $0.value.contains(business.consequence) && $0.value.contains(String(localized: .BusinessDecisions.decisionOnMac)) })
        #expect(details.feedback.filter { $0.value.contains(question.question) }.count == 1)
        for field in [question.context, question.verifiedFacts, question.missingEvidence, question.mergeImpact] {
            #expect(details.feedback.contains { $0.value == field })
        }
        #expect((defaults.persistentDomain(forName: domain) ?? [:]) as NSDictionary == original)
        #expect(gitlab.requests.isEmpty)
        let directory = ProcessInfo.processInfo.environment["MERGETETHER_BUSINESS_PREVIEW"].map { URL(fileURLWithPath: $0) }
        for count in 0...1 {
            var limited = question
            limited.business = .init(requirement: business.requirement, consequence: business.consequence,
                options: Array(business.options.prefix(count)), sources: business.sources)
            let pending = BusinessDecisionRecord(key: record.key, question: limited, evidence: record.evidence)
            if count == 0 {
                try await checkRequestOptions(from: pending, to: record, restart: language == "pl")
            }
            var written = BusinessDecision.Selection()
            #expect(pending.newAnswer(for: written) == nil)
            #expect(pending.question.business?.singleSuggestion == (count == 1 ? business.options.first : nil))
            #expect(pending.actionLabel == .BusinessDecisions.decisionReview)
            written.text = "Preserve card access at the kiosk."
            let response = try #require(pending.newAnswer(for: written))
            #expect(response.option == nil && response.detail == written.text)
            #expect(pending.answering(written)?.savedSelection == written)
            try await checkKeyboard(pending, selection: written)
            if let directory {
                try render(BusinessDecisionSheet(record: pending, requestOptions: { pending }) { _, _, _ in },
                    name: count == 0 ? "written" : "single", size: .init(width: 600, height: 876),
                    language: language, directory: directory, dark: true)
            }
        }

        if let directory {
            try render(CommandCenterMRCard(row: row, monitor: monitor, onDetails: {}).padding(14),
                       name: "card", size: .init(width: 438, height: 358), language: language, directory: directory)
            try render(view, name: "open", size: .init(width: 816, height: 718), language: language, directory: directory)
            try render(BusinessDecisionSheet(record: record, expanded: true) { _, _, _ in },
                name: "evidence", size: .init(width: 816, height: 1010), language: language, directory: directory)
            try render(CommandCenterMRDetail(item: item, monitor: monitor),
                name: "details", size: .init(width: 820, height: 700), language: language, directory: directory)
            var conditional = BusinessDecision.Selection()
            conditional.choice = .option(1)
            try render(BusinessDecisionSheet(record: record, selection: conditional) { _, _, _ in },
                name: "conditional", size: .init(width: 816, height: 718), language: language, directory: directory, dark: true)
            try render(BusinessDecisionSheet(record: record, selection: conditional, step: .answer) { _, _, _ in },
                name: "followup", size: .init(width: 680, height: 552), language: language, directory: directory, dark: true)
            try render(BusinessDecisionSheet(record: record, selection: conditional) { _, _, _ in },
                name: "narrow", size: .init(width: 454, height: 1050), language: language, directory: directory)
        }
        var selection = BusinessDecision.Selection()
        selection.choice = .option(0)
        let chosen = try #require(record.answering(selection))
        try await checkKeyboard(record, selection: selection)
        #expect(settings.businessDecisions(for: target) == [record])
        #expect(gitlab.requests.isEmpty)
        if let directory {
            try render(BusinessDecisionSheet(record: record, selection: selection) { _, _, _ in },
                name: "selected", size: .init(width: 816, height: 718), language: language, directory: directory)
        }
        var waiting = chosen
        waiting.deferredCheck = try BusinessDecisionSubmission(record, settings: settings, glab: glab).deferredCheck
        try #require(settings.agentContexts.saveDecisions([waiting], for: record.key))
        let queued = BusinessDecisionPresentation(row: row, monitor: monitor)
        #expect(queued.saved == [waiting])
        #expect(queued.pending.isEmpty)
        #expect(queued.pendingNoteIDs == [record.noteID])
        #expect(!monitor.isCheckingDecision(waiting))
        #expect(monitor.agentQuestionContext().cards.first { $0.url == request.webURL }?.businessQuestions == nil)
        let heldBoard = RemoteBoardAdapter.board(monitor: monitor, session: UUID(), account: "author@\(host)")
        let held = try #require(heldBoard.lanes.flatMap(\.cards).first { $0.url == request.webURL })
        #expect(held.presentation?.status == String(localized: .BusinessDecisions.decisionSaved))
        #expect(!held.actions.contains { $0.kind == .prepare || $0.kind == .merge || $0.kind == .enqueueMerge })
        #expect(!String(decoding: try JSONEncoder().encode(held), as: UTF8.self).contains(business.options[0].outcome))
        if let directory {
            try render(BusinessDecisionSheet(record: record, selection: selection, activity: .init(id: "active")) { _, _, _ in },
                name: "busy", size: .init(width: 816, height: 440), language: language, directory: directory, dark: true)
            try render(CommandCenterMRCard(row: row, monitor: monitor, onDetails: {}).padding(14),
                       name: "waiting", size: .init(width: 438, height: 440), language: language, directory: directory)
            waiting.deferredCheck?.requiresRetry = true
            try #require(settings.agentContexts.saveDecisions([waiting], for: record.key))
            try render(CommandCenterMRDetail(item: item, monitor: monitor),
                       name: "paused", size: .init(width: 820, height: 780), language: language, directory: directory)
        }
        try #require(settings.agentContexts.saveDecisions([chosen], for: chosen.key))
        let saved = BusinessDecisionPresentation(row: row, monitor: monitor)
        #expect(saved.primary?.cardMessage == business.options.first?.outcome)
        #expect(saved.saved == [chosen])
        #expect(chosen.savedSelection == selection)
        #expect(saved.pending.isEmpty)
        #expect(monitor.agentQuestionContext().cards.first { $0.url == request.webURL }?.businessQuestions == nil)
        if let directory {
            try render(CommandCenterMRCard(row: row, monitor: monitor, onDetails: {}).padding(14),
                       name: "saved", size: .init(width: 438, height: 358), language: language, directory: directory)
            try render(BusinessDecisionSheet(record: chosen) { _, _, _ in },
                name: "edit", size: .init(width: 816, height: 760), language: language, directory: directory)
        }
        selection.choice = .custom
        selection.text = "Keep the west door open."
        #expect(chosen.answering(selection)?.savedSelection == selection)
        selection.choice = .option(1)
        selection.text = language == "pl" ? "Goście mogą przedłużyć wypożyczenie u bibliotekarza."
                                            : "Guests can renew their books at the staffed desk."
        let updated = try #require(chosen.answering(selection))
        #expect(updated.savedSelection.choice == .option(1))
        #expect(updated.savedSelection.text == selection.text)
        var editor = updated.savedSelection
        editor.choice = .custom
        #expect(editor.text.isEmpty)
        try #require(settings.agentContexts.saveDecisions([updated], for: chosen.key))
        if let directory {
            try render(CommandCenterMRDetail(item: item, monitor: monitor),
                name: "saved-details", size: .init(width: 820, height: 740), language: language, directory: directory)
        }
        #expect(gitlab.requests.isEmpty)
    }

    /// Drive the same sheet the owner opened. A refreshed comparison must submit the new
    /// question, with an explicit choice, even though the panel originally held a written question.
    private func checkRequestOptions(from written: BusinessDecisionRecord, to comparison: BusinessDecisionRecord,
                                     restart: Bool) async throws {
        var requests = 0
        var submitted: BusinessDecisionRecord?
        let sheet = BusinessDecisionSheet(record: written, requestOptions: {
            requests += 1
            return comparison
        }) { question, selection, confirmation in
            guard let confirmation else { throw BusinessDecisionSubmission.Activity(id: "current") }
            #expect(confirmation.activity.id == "current")
            #expect(confirmation.restart == restart)
            submitted = question.answering(selection)
        }
        let host = NSHostingView(rootView: sheet.frame(width: 816, height: 830).environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 816, height: 830),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        // Offscreen scroll views omit their children from the AppKit array. Query the rendered
        // accessibility elements by label instead of relying on a particular card or button position.
        func button(_ name: String) -> AnyObject? {
            host.layoutSubtreeIfNeeded()
            let columns = [host.bounds.width - 44, 44] + Array(stride(from: 84, to: host.bounds.width - 60, by: 56))
            for x in columns {
                for y in stride(from: 6, to: host.bounds.height, by: 12) {
                    let point = window.convertPoint(toScreen: host.convert(.init(x: x, y: y), to: nil))
                    guard let node = host.accessibilityHitTest(point) as AnyObject?,
                          node.accessibilityRole?() == .button else { continue }
                    if node.accessibilityLabel?()?.contains(name) == true { return node }
                }
            }
            return nil
        }
        func field(in view: NSView) -> NSTextField? {
            if let input = view as? NSTextField, input.isEditable { return input }
            for child in view.subviews {
                if let input = field(in: child) { return input }
            }
            return nil
        }
        let custom = String(localized: .BusinessDecisions.decisionCustom)
        let save = String(localized: .BusinessDecisions.decisionSave)
        let ask = String(localized: .BusinessDecisions.decisionRequestOptions)
        #expect(requests == 0)
        #expect(button(custom) == nil)
        #expect(button(save)?.isAccessibilityEnabled?() == false)
        try #require(button(ask)?.accessibilityPerformPress?() == true)
        let deadline = ContinuousClock.now + .seconds(20)
        while button(custom) == nil, ContinuousClock.now < deadline { await Task.yield() }
        let first = try #require(comparison.question.business?.availableOptions.first)
        let title = String(localized: .BusinessDecisions.decisionRecommended("A. " + first.title))
        #expect(requests == 1)
        #expect(button(ask) == nil)
        #expect(button(custom) != nil)
        #expect(button(save)?.isAccessibilityEnabled?() == false)
        #expect(submitted == nil)
        let next = String(localized: .BusinessDecisions.decisionContinue)
        let back = String(localized: .BusinessDecisions.decisionBack)
        let second = try #require(comparison.question.business?.availableOptions.last)
        try #require(second.followUpQuestion != nil)
        let answer = "Use the staffed desk for guests."
        try #require(button("B. " + second.title)?.accessibilityPerformPress?() == true)
        while button(next) == nil, ContinuousClock.now < deadline { await Task.yield() }
        try #require(button(next)?.isAccessibilityEnabled?() == true)
        #expect(button(save) == nil)
        #expect(field(in: host) == nil)
        try #require(button(next)?.accessibilityPerformPress?() == true)
        while button(back) == nil, ContinuousClock.now < deadline { await Task.yield() }
        #expect(button(custom) == nil)
        #expect(button(save)?.isAccessibilityEnabled?() == false)
        let input = try #require(field(in: host))
        try #require(window.makeFirstResponder(input))
        let editor = try #require(input.currentEditor() as? NSTextView)
        editor.insertText(answer, replacementRange: editor.selectedRange())
        while button(save)?.isAccessibilityEnabled?() != true, ContinuousClock.now < deadline { await Task.yield() }
        #expect(button(save)?.isAccessibilityEnabled?() == true)
        try #require(button(back)?.accessibilityPerformPress?() == true)
        while button(next) == nil, ContinuousClock.now < deadline { await Task.yield() }
        try #require(button(next)?.accessibilityPerformPress?() == true)
        while button(back) == nil, ContinuousClock.now < deadline { await Task.yield() }
        #expect(field(in: host)?.stringValue == answer)
        #expect(button(save)?.isAccessibilityEnabled?() == true)
        try #require(button(back)?.accessibilityPerformPress?() == true)
        while button(next) == nil, ContinuousClock.now < deadline { await Task.yield() }
        #expect(submitted == nil)
        try #require(button(title)?.accessibilityPerformPress?() == true)
        while button(save)?.isAccessibilityEnabled?() != true, ContinuousClock.now < deadline { await Task.yield() }
        try #require(button(save)?.accessibilityPerformPress?() == true)
        let saveOnly = String(localized: .BusinessDecisions.decisionSaveOnly)
        let saveRestart = String(localized: .BusinessDecisions.decisionSaveRestart)
        while button(saveRestart) == nil, ContinuousClock.now < deadline { await Task.yield() }
        #expect(button(saveOnly) != nil)
        #expect(submitted == nil)
        try #require(button(back)?.accessibilityPerformPress?() == true)
        while button(save)?.isAccessibilityEnabled?() != true, ContinuousClock.now < deadline { await Task.yield() }
        try #require(button(save)?.accessibilityPerformPress?() == true)
        while button(saveOnly) == nil, ContinuousClock.now < deadline { await Task.yield() }
        try #require(button(restart ? saveRestart : saveOnly)?.accessibilityPerformPress?() == true)
        while submitted == nil, ContinuousClock.now < deadline { await Task.yield() }
        #expect(submitted?.question == comparison.question)
        #expect(submitted?.answer?.option == first)
    }

    /// Exercise the sheet's real key equivalents offscreen with a complete answer and Save enabled.
    private func checkKeyboard(_ record: BusinessDecisionRecord, selection: BusinessDecision.Selection) async throws {
        let sheet = BusinessDecisionSheet(record: record, selection: selection) { _, _, _ in
            Issue.record("Return or Escape submitted the selection")
        }
        let host = NSHostingView(rootView: sheet.frame(width: 816, height: 718))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 816, height: 718),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        func send(_ key: UInt16, _ characters: String) throws -> Bool {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: key))
            return host.performKeyEquivalent(with: event)
        }
        #expect(try !send(36, "\r"))
        #expect(try send(53, "\u{1B}"))
        await Task.yield()
    }

    private func render<Content: View>(_ content: Content, name: String, size: CGSize, language: String,
                                       directory: URL, dark: Bool = false) throws {
        let root = content.frame(width: size.width, height: size.height, alignment: .top)
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.locale, Locale(identifier: language))
            .environment(\.colorScheme, dark ? .dark : .light)
        let view = NSHostingView(rootView: root)
        view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        view.frame = .init(origin: .zero, size: size)
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        view.layoutSubtreeIfNeeded()
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: directory.appending(path: "\(language)-\(name).png"))
    }

    private func question(in language: String) throws -> BusinessDecisionRecord.Question {
        let english = try #require(try BusinessDecisionFixture.comparedNote().manualDecision)
        guard language == "pl" else { return english }
        return .init(context: "Instrukcja zakłada, że w kiosku trzeba mieć konto biblioteczne. Dziś goście mogą tam przedłużać wypożyczenia samą kartą.",
            verifiedFacts: "W serwisie i aplikacji trzeba mieć konto. Nowy warunek w kiosku wyklucza gości.",
            missingEvidence: "Nie znamy liczby gości korzystających z kiosku.",
            question: "Czy przedłużenie wypożyczenia w kiosku ma wymagać konta w bibliotece?",
            mergeImpact: "Przed scaleniem trzeba uzgodnić regułę dla kiosku.",
            business: .init(requirement: "Wysyłaj potwierdzenia w serwisie, aplikacji i kiosku.",
                consequence: "Obowiązkowe konto uniemożliwi gościom przedłużanie wypożyczeń w kiosku.",
                options: [
                    .init(title: "Zachowaj dostęp dla gości", outcome: "Goście nadal przedłużą wypożyczenie samą kartą.",
                          tradeOff: "Instrukcja będzie wymagać poprawki.", scope: "Wyłącz kiosk z kryterium wysyłki potwierdzeń w trzech kanałach.",
                          nextStep: "Sprawdzę wysyłkę w serwisie i aplikacji oraz dostęp gości w kiosku.",
                          recommendation: "Goście zachowają dostęp do usługi."),
                    .init(title: "Wymagaj konta w bibliotece", outcome: "Bez alternatywy z kiosku skorzystają tylko osoby z kontem.",
                          tradeOff: "Goście potrzebują innej drogi przedłużenia wypożyczenia.", scope: "Wprowadź nową regułę dostępu we wszystkich kioskach.",
                          nextStep: "Przed zmianą dostępu sprawdzę uzgodnioną alternatywę dla gości.",
                          followUpQuestion: "Jak goście mają przedłużyć wypożyczenie?")
                ], sources: [.init(title: "Kryteria wysyłki", url: "https://gitlab.example.test/library/reading-room/-/issues/42"),
                             .init(title: "Instrukcja biblioteki, rozdział 2")],
                baselineOutcome: "Goście mogli przedłużać wypożyczenia w kiosku samą kartą."))
    }
}
