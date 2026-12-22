import AppKit
import Foundation
import MergeTetherRemote
import os
import SwiftUI
import Testing
@testable import MergeTether

@MainActor
struct MRDiscussionPresentationTests {
    @Test(arguments: [12, 42, 99])
    func openingAQuoteWaitsForTheThreadAndFallsBackToDiscussionsIfMissing(_ noteID: Int) async throws {
        let suite = "DiscussionJump.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        let glab = gitlab.service(host: target.host, username: target.username)
        glab.authStatus = .authenticated
        settings.gitLabEnabled = true
        settings.glabPath = glab.glabPath
        settings.resolvedHost = target.host
        let monitor = TodoMonitorService(settings: settings, glab: glab, managed: true)
        defer { monitor.stopTimer() }
        try #require(glab.confirmAuthenticatedAccount(.init(host: target.host, username: target.username, userID: 3),
            revision: glab.accountRevision))
        let request = try MRDependencyPresentationTests().request(2, project: 1)
        let item = MergeRequestAttentionMonitor.Item(id: request.mergeRequestID, title: request.title,
            url: request.webURL, mergeRequest: request)
        // The last sentence is beyond both the collapsed preview and the background formatting threshold.
        let lastSentence = "Keep the original request ID after a timeout."
        let reply = "The new test covers that timeout."
        let longComment = String(repeating: "The retry can **duplicate** a payment.\n\n", count: 100) + lastSentence
        let discussions = (1...18).map { id -> [String: Any] in
            let note: [String: Any] = ["id": id, "system": false, "resolvable": true, "resolved": false,
                "body": id == 12 ? longComment : "Another discussion", "author": ["id": 3, "username": "me"]]
            var notes = [note]
            if id == 12 {
                notes.append(["id": 42, "system": false, "resolvable": true, "resolved": false,
                              "body": reply, "author": ["id": 7, "username": "author"]])
            }
            return ["id": "thread-\(id)", "notes": notes]
        }
        gitlab.handler = { call in
            if call.endpoint == "/user" || call.endpoint == "/users/3" {
                return try InMemoryGitLab.json(["id": 3, "username": "me", "name": "Reviewer", "bot": false])
            }
            if call.endpoint == "/users/7" {
                return try InMemoryGitLab.json(["id": 7, "username": "author", "name": "Author", "bot": false])
            }
            if call.endpoint.hasPrefix("/projects/1/merge_requests/2/discussions") {
                gitlab.write("loading")
                try await gitlab.waitFor("loaded")
                return try InMemoryGitLab.json(discussions)
            }
            return try gitlab.unexpected(call)
        }
        let view = CommandCenterMRDetail(item: item, monitor: monitor, initialSection: .reviewComment(noteID: noteID))
        let host = NSHostingView(rootView: view.frame(width: 720, height: 550).environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: .init(origin: .zero, size: host.fittingSize),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        let scroll = try #require(scrollView(in: host))
        let deadline = ContinuousClock.now + .seconds(5)
        while !gitlab.has("loading"), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(gitlab.has("loading"))
        #expect(scroll.contentView.bounds.minY == 0)
        gitlab.write("loaded")
        func showsDestination() -> Bool {
            guard scroll.contentView.bounds.minY > 0 else { return false }
            for y in stride(from: 4, through: 190, by: 8) {
                let point = window.convertPoint(toScreen: host.convert(.init(x: 96, y: CGFloat(y)), to: nil))
                let element = host.accessibilityHitTest(point) as AnyObject?
                if noteID == 12 || noteID == 42 {
                    guard let text = element as? any NSAccessibilityProtocol,
                          text.accessibilityRole() == .staticText else { continue }
                    if (text.accessibilityValue() as? String)?.contains(noteID == 12 ? lastSentence : reply) == true { return true }
                } else if element?.accessibilityLabel?()?.contains(String(localized: .MRDiscussions.mrDiscussionsTitle)) == true {
                    return true
                }
            }
            return false
        }
        while !showsDestination(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
            host.layoutSubtreeIfNeeded()
        }
        #expect(showsDestination())
        #expect(gitlab.requests.allSatisfy { $0.method == "GET" })
    }

    @Test func discussionLoadingProgressAppearsOnlyInsideTheExpandedSection() {
        let draft = GitLabDraftNote(id: 10, authorID: 9, note: "Private comment", discussionID: nil, position: nil)
        let snapshot = MRDiscussionSnapshot(discussions: [], drafts: [draft], origins: [:])

        func height(isExpanded: Bool, isLoading: Bool, hasLoaded: Bool, isManuallyRefreshing: Bool = false) -> CGFloat {
            let view = MRDiscussionThreadsView(snapshot: snapshot, mergeRequestURL: target.url, currentUsername: target.username,
                isLoading: isLoading, hasError: false, hasLoaded: hasLoaded, isManuallyRefreshing: isManuallyRefreshing,
                expansion: .constant(isExpanded), onRefresh: {})
            return NSHostingView(rootView: view.frame(width: 410)).fittingSize.height
        }

        let ready = height(isExpanded: true, isLoading: false, hasLoaded: true)
        #expect(height(isExpanded: true, isLoading: true, hasLoaded: false) > ready)
        #expect(height(isExpanded: true, isLoading: true, hasLoaded: true, isManuallyRefreshing: true) > ready)
        #expect(height(isExpanded: true, isLoading: true, hasLoaded: true) == ready)
        #expect(height(isExpanded: false, isLoading: true, hasLoaded: false)
                == height(isExpanded: false, isLoading: false, hasLoaded: true))
    }

    @Test func scrollingDraftDiscussionsKeepsTheDocumentHeightStable() async throws {
        let longFeedback = String(repeating: "Check [the example](https://example.test) and **update the tests**.\n\n", count: 80)
        let discussions = (0..<48).map { index in
            GitLabMergeRequestDiscussion(id: "thread-\(index)", notes: [
                .init(id: index + 1, author: .init(id: 7, username: "reviewer", name: "Reviewer"), system: false,
                      resolvable: true, resolved: false, resolvedBy: nil,
                      body: "Review feedback \(index)\n\n" + (index % 3 == 0 ? longFeedback : ""))
            ])
        }
        let drafts = discussions.enumerated().compactMap { index, discussion -> GitLabDraftNote? in
            guard index % 3 != 0 else { return nil }
            return GitLabDraftNote(id: index + 1, authorID: 9, note: String(repeating: "**Reply** with [details](https://example.test).\n\n",
                count: index % 9 == 1 ? 24 : 1), discussionID: discussion.id, position: nil)
        }
        let snapshot = MRDiscussionSnapshot(discussions: discussions, drafts: drafts, origins: [:])
        let bounds = CGRect(x: 0, y: 0, width: 410, height: 510)
        let view = NSHostingView(rootView: ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Overview").frame(height: 320)
                MRDiscussionThreadsView(snapshot: snapshot.pendingPublication, mergeRequestURL: target.url, currentUsername: target.username,
                    isLoading: false, hasError: false, hasLoaded: true, expandPendingDrafts: true,
                    selection: .constant(.init()), onRefresh: {})
                MRDiscussionThreadsView(snapshot: snapshot.remainingDiscussions, mergeRequestURL: target.url, currentUsername: target.username,
                    isLoading: false, hasError: false, hasLoaded: true, onRefresh: {})
                Text("History")
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }.frame(width: bounds.width, height: bounds.height))
        let window = NSWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))

        let scroll = try #require(scrollView(in: view))
        let document = try #require(scroll.documentView)
        let initialHeight = document.frame.height
        try #require(initialHeight > bounds.height * 4)
        for step in Array(1...20) + Array((0..<20).reversed()) {
            let travel = document.frame.height - scroll.contentView.bounds.height
            scroll.contentView.scroll(to: CGPoint(x: 0, y: travel * CGFloat(step) / 20))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await Task.sleep(for: .milliseconds(15))
            try #require(abs(document.frame.height - initialHeight) <= 1,
                         "Scrolling changed the height of unchanged discussions")
            if step == 20 { #expect(scroll.contentView.bounds.origin.y >= travel - 1) }
        }
        #expect(scroll.contentView.bounds.origin.y == 0)
    }

    private func scrollView(in view: NSView) -> NSScrollView? {
        (view as? NSScrollView) ?? view.subviews.lazy.compactMap { scrollView(in: $0) }.first
    }

    @Test func preparedFingerprintTracksLoadedTextAndReadableFailures() async throws {
        var live = try threads()
        var fails = false
        let store = MRDiscussionStore(load: { _ in
            if fails { throw GlabError.notAuthenticated }
            return live
        }, assessmentDirectory: URL(fileURLWithPath: "/nonexistent"))
        defer { store.cancel() }
        let glab = glab()
        await store.refresh(target: target, glab: glab)
        let original = try #require(store.discussionFingerprint)
        #expect(original == ReviewVerdict.fingerprint(live))
        live = try threads("Edited comment")
        await store.refresh(target: target, glab: glab)
        let edited = try #require(store.discussionFingerprint)
        #expect(edited == ReviewVerdict.fingerprint(live) && edited != original)
        fails = true
        await store.refresh(target: target, glab: glab)
        #expect(store.hasError && store.hasLoaded && store.discussionFingerprint == edited)
        store.clear()
        #expect(store.discussionFingerprint == nil)
    }

    @Test func preparedCitationsFollowHeadTextErrorsAndAccountEpoch() async throws {
        var live = try threads()
        var fails = false
        let store = MRDiscussionStore(load: { _ in
            if fails { throw GlabError.notAuthenticated }
            return live
        }, assessmentDirectory: URL(fileURLWithPath: "/nonexistent"))
        defer { store.cancel() }
        let glab = glab()
        await store.refresh(target: target, glab: glab)
        var request = try presentationRequest()
        let original = try #require(store.discussionFingerprint)
        let status = AuthorFeedbackStatus(head: "abc", fingerprint: original,
            semanticContextFingerprint: request.semanticContextFingerprint, phase: .complete)
        let finding = AuthorFeedbackPolicy.Finding(id: 3, discussionID: "thread", reviewerID: 7,
            reviewerUsername: "alice", state: .needsChanges, reason: "Requirement", waitingForReviewers: [], sourceNoteID: 3)
        func context() -> MRCommentCitation.Context? {
            store.citationContext(target: target, request: request, accountRevision: glab.accountRevision)
        }
        #expect(context()?.finding(finding, status: status)?.note.body == "Published comment")
        request = try presentationRequest(head: "changed")
        #expect(context()?.finding(finding, status: status) == nil)
        request = try presentationRequest(description: "Changed context")
        #expect(context()?.finding(finding, status: status) == nil)
        request = try presentationRequest()
        #expect(context()?.finding(finding, status: status)?.id == 3)
        live = try threads("Edited comment")
        await store.refresh(target: target, glab: glab)
        #expect(context()?.comment(3, fingerprint: original) == nil)
        #expect(context()?.comment(3, fingerprint: store.discussionFingerprint)?.note.body == "Edited comment")
        fails = true
        await store.refresh(target: target, glab: glab)
        #expect(context() == nil)
        fails = false
        await store.refresh(target: target, glab: glab)
        glab.currentUsername = "other"; glab.currentUsername = target.username
        #expect(!store.hasCurrentTarget(target, accountRevision: glab.accountRevision))
        #expect(context() == nil)
    }

    @Test func preparedSnapshotsFollowDraftsAssessmentAndAuthorKindChanges() async throws {
        let notes = try threads() + [.init(id: "reply", notes: [
            .init(id: 4, author: .init(id: 9, username: "me", name: "Me"), system: false,
                resolvable: false, resolved: false, resolvedBy: nil, body: "Published answer")])]
        let store = MRDiscussionStore(load: { _ in notes }, assessmentDirectory: URL(fileURLWithPath: "/nonexistent"))
        defer { store.cancel() }
        let glab = glab()
        await store.refresh(target: target, glab: glab)
        let pending = ReReviewAssessment(notes: [.init(noteID: 3, state: .blocking, reason: "Required")])
        let addressed = ReReviewAssessment(notes: [.init(noteID: 3, state: .addressed, reason: "Answered", publishedReplyNoteID: 4)])
        func snapshot(_ drafts: [GitLabDraftNote] = [], _ assessment: ReReviewAssessment? = nil) -> MRDiscussionSnapshot {
            store.presentationSnapshot(target: target, accountRevision: glab.accountRevision,
                drafts: drafts, assessment: assessment, authorID: 9)
        }
        #expect(snapshot([], pending).threads.first?.feedback == .pending)
        let draft = GitLabDraftNote(id: 10, authorID: 9, note: "Private reply", discussionID: "thread", position: nil)
        #expect(snapshot([draft], pending).threads.first?.drafts.map(\.id) == [10])
        let completed = try #require(snapshot([], addressed).threads.first)
        #expect(completed.feedback == .addressed && completed.verifiedReplyAuthors == ["me"])
        #expect(completed.drafts.isEmpty)
        glab.notifyFeedbackAccountKind(userID: 7, kind: .automation, host: target.host,
            username: target.username, accountRevision: glab.accountRevision)
        #expect(snapshot([], addressed).threads.first?.origins[3] == .botAccount)
        glab.currentUsername = "other"; glab.currentUsername = target.username
        #expect(snapshot([], addressed).threads.isEmpty)
        store.clear()
        #expect(snapshot().threads.isEmpty)
    }

    private let target = MRDiscussionTarget(host: "gitlab.example.test", username: "me", projectID: 1, iid: 2,
        url: URL(string: "https://gitlab.example.test/group/repo/-/merge_requests/2")!)
    private func glab() -> GlabService {
        let glab = GlabService()
        glab.resolvedHost = target.host; glab.currentUsername = target.username
        return glab
    }
    private func threads(_ body: String = "Published comment") throws -> [GitLabMergeRequestDiscussion] {
        [.init(id: "thread", notes: [
            .init(id: 3, author: .init(id: 7, username: "alice", name: "Alice"), system: false,
                  resolvable: true, resolved: false, resolvedBy: nil, body: body)
        ])]
    }
    private func presentationRequest(head: String = "abc", description: String? = nil) throws -> GitLabMergeRequest {
        var json: [String: Any] = ["project_id": 1, "iid": 2, "title": "Example",
            "author": ["id": 9, "username": "me", "name": "Me"], "web_url": target.url.absoluteString,
            "state": "opened", "sha": head, "source_branch": "feature", "target_branch": "main", "labels": []]
        json["description"] = description
        return try JSONDecoder().decode(GitLabMergeRequest.self, from: JSONSerialization.data(withJSONObject: json))
    }
}

@MainActor
struct MRDiscussionMarkdownCacheTests {
    @Test func collapsedDescriptionsAndCitationsBoundWorkAndKeepExactSourceIdentity() async throws {
        let beginning = "**Feedback**\n\n" + String(repeating: "👩‍💻 ", count: 300)
        let source = beginning + "Original ending"
        let preview = MRMarkdownInput(source, expanded: false)
        #expect(preview == MRMarkdownInput(beginning + "Edited ending", expanded: false))
        #expect(preview != MRMarkdownInput(source, expanded: true))
        #expect(MRMarkdownInput("é", expanded: true) != MRMarkdownInput("e\u{301}", expanded: true))
        #expect(MRMarkdownInput("Short", expanded: false) == MRMarkdownInput("Short", expanded: true))
        let renders = Renders()
        let text = try #require(await preview.render(using: renders.format))
        #expect(renders.sources == [String(source.prefix(512))])
        #expect(String(text.characters).hasPrefix("Feedback\n\n👩‍💻 "))
        #expect(String(text.characters).hasSuffix("…"))
        let full = try #require(await MRMarkdownInput(source, expanded: true).render())
        #expect(String(full.characters).hasSuffix("Original ending"))
    }

    @Test func collapsedFormattingUsesSafeLinksAndBoundedFallbackText() async throws {
        let unsafe = MRMarkdownInput("[unsafe](file:///private/local) ![image](https://example.test/image.png)", expanded: false)
        let rendered = try #require(await unsafe.render())
        #expect(rendered.runs.allSatisfy { $0.link == nil && $0.imageURL == nil })
        let source = String(repeating: "x", count: 700)
        let preview = MRMarkdownInput(source, expanded: false)
        let fallback = try #require(await preview.render { _ in nil })
        #expect(String(fallback.characters) == String(source.prefix(512)) + "…")
        #expect(MRMarkdownInput(source, expanded: true).placeholder == preview.placeholder)
    }

    @Test func aPreviewCutInsideAPublicationMarkerNeverDisplaysTheFragment() async throws {
        let body = String(repeating: "x", count: 490)
        let source = body + SafeMarkdown.publishAllOnlyMarker + "More"
        let input = MRMarkdownInput(source, expanded: false)
        #expect(input.placeholder == body + "…")
        #expect(MRMarkdownInput(source, expanded: true).placeholder == input.placeholder)
        let text = try #require(await input.render())
        #expect(String(text.characters) == body + "…")
    }

    private struct Renders: Sendable {
        private let log = OSAllocatedUnfairLock(initialState: [String]())
        var sources: [String] { log.withLock { $0 } }
        func format(_ body: String) -> AttributedString? {
            #expect(!Thread.isMainThread)
            log.withLock { $0.append(body) }
            return SafeMarkdown.render(body)
        }
    }

    @Test func collapsedPreviewOnlyRendersTheBeginningAndReusesItAfterTailEdits() async throws {
        let renders = Renders()
        let cache = MRDiscussionMarkdownCache(render: renders.format)
        let beginning = "**Feedback**\n\n" + String(repeating: "👩‍💻 ", count: 300)
        let source = beginning + "\n\nOriginal ending"

        let input = MRMarkdownInput(source, expanded: false)
        let preview = try #require(await input.render(using: cache.render))
        let edited = MRMarkdownInput(beginning + "\n\nEdited ending", expanded: false)
        #expect(await edited.render(using: cache.render) == preview)
        #expect(renders.sources == [String(beginning.prefix(512))])
        #expect(String(preview.characters).hasPrefix("Feedback\n\n👩‍💻 "))

        let expanded = await MRMarkdownInput(source, expanded: true).render(using: cache.render)
        #expect(expanded.map { String($0.characters).hasSuffix("Original ending") } == true)
        #expect(renders.sources.last == source)
    }

    @Test func firstLayoutReusesShortTextAndLeavesLargeBodiesToTheWorker() async throws {
        let calls = OSAllocatedUnfairLock(initialState: [String]())
        let cache = MRDiscussionMarkdownCache { text in
            if text.utf8.count > 2_048 { #expect(!Thread.isMainThread) }
            calls.withLock { $0.append(text) }
            return SafeMarkdown.render(text)
        }
        let source = String(repeating: "x", count: 30_000)
        let preview = MRMarkdownInput(source, expanded: false)
        let reply = MRMarkdownInput("**Reply**", expanded: true)
        #expect(cache.immediateText(for: preview)?.characters.last == "…")
        #expect(cache.immediateText(for: reply).map { String($0.characters) } == "Reply")
        #expect(cache.immediateText(for: reply) != nil)
        let expanded = MRMarkdownInput(source, expanded: true)
        #expect(cache.immediateText(for: expanded) == nil)
        #expect(calls.withLock { $0 } == [String(source.prefix(512)), "**Reply**"])
        _ = await expanded.render(using: cache.render)
        #expect(cache.immediateText(for: expanded)?.characters.count == source.count)
        _ = await expanded.render(using: cache.render)
        #expect(calls.withLock { $0.count } == 3)
    }

    @Test func collapsedPreviewFallsBackToABoundedPlainTextExcerpt() async throws {
        let cache = MRDiscussionMarkdownCache(render: { _ in nil })
        let source = String(repeating: "x", count: 600)

        let long = try #require(await MRMarkdownInput(source, expanded: false).render(using: cache.render))
        let short = try #require(await MRMarkdownInput("Short text", expanded: false).render(using: cache.render))
        #expect(String(long.characters) == String(source.prefix(512)) + "…")
        #expect(String(short.characters) == "Short text")
    }

    @Test func rendersHeadingsAndParagraphsInCommentBodies() async {
        let rendered = await MRDiscussionMarkdownCache().render("# Feedback\n\nPlease update **this**.")

        #expect(rendered.map { String($0.characters) } == "Feedback\n\nPlease update this.")
    }

    @Test func reusesSanitizedMarkdownUntilItsExactSourceChanges() async {
        let renders = Renders()
        let cache = MRDiscussionMarkdownCache(render: renders.format)
        let source = "**Feedback** [unsafe](file:///private/local) ![image](https://example.test/image.png)"
        let rendered = await cache.render(source)
        #expect(await cache.render(source) == rendered)
        #expect(renders.sources == [source])
        #expect(rendered?.runs.allSatisfy { $0.link == nil && $0.imageURL == nil } == true)
        #expect(await cache.render("Edited **feedback**").map { String($0.characters) } == "Edited feedback")
        #expect(renders.sources.count == 2)
    }

    @Test func boundsRetainedBodiesAndEvictsTheLeastRecentlyUsedSource() async {
        let renders = Renders()
        let cache = MRDiscussionMarkdownCache(capacity: 2, maximumSourceBytes: 12, render: renders.format)
        for key in ["first", "second", "first", "third", "first", "second"] {
            _ = await cache.render(key)
        }
        #expect(renders.sources == ["first", "second", "third", "second"])
        let oversized = String(repeating: "x", count: 13)
        _ = await cache.render(oversized)
        _ = await cache.render(oversized)
        #expect(renders.sources.suffix(2) == [oversized, oversized])
    }

    @Test func byteDistinctUnicodeSourcesKeepTheirOwnRenderedText() async {
        let cache = MRDiscussionMarkdownCache()
        let composed = "caf\u{00E9}"
        let decomposed = "cafe\u{0301}"
        #expect(await cache.render(composed).map { Array(String($0.characters).utf8) } == Array(composed.utf8))
        #expect(await cache.render(decomposed).map { Array(String($0.characters).utf8) } == Array(decomposed.utf8))
    }
}
