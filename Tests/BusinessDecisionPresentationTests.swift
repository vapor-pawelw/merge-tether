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
        let monitor = TodoMonitorService(settings: settings, glab: glab, assistantDependencies: assistants)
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
        let view = BusinessDecisionSheet(record: record) { _ in Issue.record("Opening a sheet submitted a choice") }
        let hostView = NSHostingView(rootView: view.frame(width: 440, height: 610))
        // then
        #expect(hostView.fittingSize.height > 0)
        #expect(presentation.pending.count == 1)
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
        if let directory {
            try render(CommandCenterMRCard(row: row, monitor: monitor, onDetails: {}).padding(14),
                       name: "card", size: .init(width: 438, height: 358), language: language, directory: directory)
            try render(view, name: "open", size: .init(width: 816, height: 718), language: language, directory: directory)
            try render(BusinessDecisionSheet(record: record, expanded: true) { _ in },
                name: "evidence", size: .init(width: 816, height: 1110), language: language, directory: directory)
            try render(CommandCenterMRDetail(item: item, monitor: monitor),
                name: "details", size: .init(width: 820, height: 700), language: language, directory: directory)
            var conditional = BusinessDecision.Selection()
            conditional.choice = .option(1)
            try render(BusinessDecisionSheet(record: record, selection: conditional) { _ in },
                name: "conditional", size: .init(width: 816, height: 814), language: language, directory: directory, dark: true)
            try render(BusinessDecisionSheet(record: record, selection: conditional) { _ in },
                name: "narrow", size: .init(width: 454, height: 1050), language: language, directory: directory)
        }
        var selection = BusinessDecision.Selection()
        selection.choice = .option(0)
        let chosen = try #require(record.answering(selection))
        try await checkKeyboard(record, selection: selection)
        #expect(settings.businessDecisions(for: target) == [record])
        #expect(gitlab.requests.isEmpty)
        if let directory {
            try render(BusinessDecisionSheet(record: record, selection: selection) { _ in },
                name: "selected", size: .init(width: 816, height: 718), language: language, directory: directory)
        }
        try #require(settings.agentContexts.saveDecisions([chosen], for: chosen.key))
        let saved = BusinessDecisionPresentation(row: row, monitor: monitor)
        #expect(saved.primary?.cardMessage == business.options.first?.outcome)
        #expect(saved.pending.isEmpty)
        #expect(monitor.agentQuestionContext().cards.first { $0.url == request.webURL }?.businessQuestions == nil)
        if let directory {
            try render(CommandCenterMRCard(row: row, monitor: monitor, onDetails: {}).padding(14),
                       name: "saved", size: .init(width: 438, height: 358), language: language, directory: directory)
            try render(BusinessDecisionSheet(record: chosen) { _ in },
                name: "edit", size: .init(width: 816, height: 760), language: language, directory: directory)
        }
        #expect(gitlab.requests.isEmpty)
    }

    /// Exercise the sheet's real key equivalents offscreen with a complete answer and Save enabled.
    private func checkKeyboard(_ record: BusinessDecisionRecord, selection: BusinessDecision.Selection) async throws {
        let sheet = BusinessDecisionSheet(record: record, selection: selection) { _ in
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
        let english = try #require(try BusinessDecisionFixture.note().manualDecision)
        guard language == "pl" else { return english }
        return .init(context: "Instrukcja zakłada, że w kiosku trzeba mieć konto biblioteczne. Dziś goście mogą tam przedłużać wypożyczenia samą kartą.",
            verifiedFacts: "W serwisie i aplikacji trzeba mieć konto. W kiosku wystarcza karta gościa.",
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
                             .init(title: "Instrukcja biblioteki, rozdział 2")]))
    }
}
