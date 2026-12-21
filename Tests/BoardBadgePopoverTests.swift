import AppKit
import MergeTetherRemote
import SwiftUI
import Testing
@testable import MergeTether

@MainActor
struct BoardBadgePopoverTests {
    @Test func aQuickPassDoesNotOpenAPreviewAfterThePointerLeaves() async {
        var presented = false
        let binding = Binding(get: { presented }, set: { presented = $0 })
        let hover = BoardHoverPopoverState(overLabel: true)
        let pending = Task { await hover.updatePresentation(binding) }
        await Task.yield()
        pending.cancel()
        await pending.value
        #expect(!presented)
    }

    @Test func hoveringShowsThePreviewAndLetsThePointerCrossIntoIt() async {
        var presented = false
        let binding = Binding(get: { presented }, set: { presented = $0 })
        var hover = BoardHoverPopoverState(overLabel: true)
        await hover.updatePresentation(binding)
        #expect(presented)

        hover.overLabel = false
        let closing = Task { [hover] in await hover.updatePresentation(binding) }
        await Task.yield()
        hover.overPopover = true
        closing.cancel()
        await closing.value
        #expect(hover.wantsPresentation)
        #expect(presented)

        hover.overPopover = false
        await hover.updatePresentation(binding)
        #expect(!presented)
    }

    @Test func clickingAHoveredNameKeepsThePreviewOpenUntilDismissed() {
        var hover = BoardHoverPopoverState(overLabel: true, isPresented: true)
        hover.togglePin()
        hover.overLabel = false
        #expect(hover.isPresented)
        #expect(hover.wantsPresentation)
        hover.togglePin()
        #expect(!hover.isPresented)
        #expect(!hover.wantsPresentation)
    }

    @Test func repositoryWithoutANumberKeepsItsFullPathForVoiceOver() throws {
        let reference = BoardMRReferenceLine(iid: nil, projectID: 1, service: .gitLab, repositoryPath: "team/mobile/app")
        try withElement(reference) { node, _ in
            #expect(node.accessibilityHelp?() == "team/mobile/app")
        }
    }

    @Test func repositoryPreviewFitsShortPathsAndWrapsLongPaths() {
        func size(_ path: String, help: Text? = nil) -> CGSize {
            NSHostingView(rootView: MRRepositoryPreview(path: path, dependencyHelp: help)).fittingSize
        }

        let compact = size("team/app")
        let nested = size(String(repeating: "engineering/group/subgroup/", count: 7) + "desktop/app")
        #expect(compact.width < nested.width)
        #expect(nested.width <= 384)
        #expect(nested.height > compact.height)
        #expect(size("team/app", help: Text("Dependency")).height > compact.height)
    }

    @Test func previewsKeepIdentityAndPathAccessibleWithoutDuplicateTooltips() throws {
        let person = PersonLabel(person: .init(name: "Alice Example", username: "alice"), showsAvatar: false)
        try withElement(person) { node, _ in
            #expect(node.accessibilityLabel?() == "Alice Example, @alice")
            #expect(node.accessibilityHelp?() != "@alice")
        }
        let reference = BoardMRReferenceLine(iid: 42, projectID: 1, service: .gitLab, repositoryPath: "team/mobile/app")
        try withElement(reference) { node, _ in
            #expect(node.accessibilityLabel?()?.contains("team/mobile/app") == true)
            #expect(node.accessibilityHelp?() != "team/mobile/app")
        }
    }

    @Test func pressingTheAuthorShowsThePreviewWithoutOpeningTheProfileOrCard() throws {
        var openedURL: URL?
        var presented = false
        let author = BoardCardAuthor(author: .init(id: 1, username: "alice", name: "Alice Example", avatarURL: nil))
            .boardCardInteraction(title: "Sort results", repositoryPath: "team/app", gitLabURL: nil) {
                Issue.record("Pressing the author opened the card")
            }
            .environment(\.gitLabPersonSourceURL, URL(string: "https://gitlab.example.test/team/app/-/merge_requests/42"))
            .environment(\.openURL, OpenURLAction { url in
                openedURL = url
                return .handled
            })
            .onPreferenceChange(BoardDetailPopoverPresentedKey.self) { presented = $0 }
        try withElement(author) { node, host in
            #expect(node.accessibilityRole?() == .button)
            #expect(node.accessibilityLabel?()?.contains("@alice") == true)
            #expect(node.accessibilityHelp?() == String(localized: .Board.boardPersonUsernameHint))
            try #require(node.accessibilityPerformPress?() == true)
            host.layoutSubtreeIfNeeded()
            #expect(presented)
            #expect(openedURL == nil)
            try #require(node.accessibilityPerformPress?() == true)
            host.layoutSubtreeIfNeeded()
            #expect(!presented)
            #expect(openedURL == nil)
        }
    }

    @Test(arguments: [
        ("https://gitlab.example.test:8443/team/app/-/merge_requests/42?tab=notes#note_7", "https://gitlab.example.test:8443/alice"),
        ("https://github.com/team/app/pull/42", "https://github.com/alice")
    ])
    func pressingThePreviewOpensTheProfileOnTheRequestsHost(source: String, expected: String) throws {
        var opened: [URL] = []
        let preview = PersonProfilePopover(person: .init(name: nil, username: "@alice"), sourceURL: URL(string: source))
            .environment(\.openURL, OpenURLAction { url in
                opened.append(url)
                return .handled
            })
        try withElement(preview) { node, _ in
            #expect(node.accessibilityRole?() == .link)
            #expect(node.accessibilityHelp?() == String(localized: .Board.boardPersonOpenProfile))
            try #require(node.accessibilityPerformPress?() == true)
            #expect(opened.map(\.absoluteString) == [expected])
        }
    }

    @Test func missingAccountDetailsDoNotCreateDeadLinks() throws {
        let person = PersonIdentity(name: "Alice", username: "alice")
        try withElement(PersonProfilePopover(person: person, sourceURL: nil)) { node, _ in
            #expect(node.accessibilityRole?() != .link)
        }
        try withElement(PersonLabel(person: .init(name: "Alice", username: nil))) { node, _ in
            #expect(node.accessibilityRole?() != .link)
            #expect(node.accessibilityRole?() != .button)
        }
    }

    @Test func blockedBadgeExplainsTheStatusBeforeOpeningDetails() throws {
        let url = try #require(URL(string: "https://gitlab.example.test/team/app/-/merge_requests/41"))
        let dependency = RemoteMRPredecessor(reference: "!41", title: "Sort results", url: url)
        try withElement(MRDependencyBadge(dependencies: .init(predecessors: [dependency]))) { node, _ in
            #expect(node.accessibilityHelp?() == String(localized: .MergeActions.mergeActionsDependencies))
        }
    }

    @Test func pressingABadgeTogglesItsPopoverWithoutOpeningTheCard() throws {
        try checkPresentation(BoardAssigneesBadge(assignees: [.init(name: "Alice", username: "alice")]))
        try checkPresentation(MRIssueTag(issues: [.init(reference: "#7", title: "Sort results")], mergeRequestURL: nil))
        try checkPresentation(MRDependencyBadge(dependencies: .init(notice: "Stack unavailable")))
        try checkPresentation(BoardApprovalProgressBadge(progress: .init(completed: 1, required: 2)))
        try checkPresentation(BoardBadgePopover { MRAgentContextBadgeLabel() } popover: { Text("Context") })
    }

    @Test func readOnlyApprovalsAndPlainIssueReferencesStayStatic() throws {
        try withElement(BoardApprovalProgressBadge(progress: nil, readOnly: true)) { node, _ in
            #expect(node.accessibilityRole?() != .button)
        }
        try withElement(MRIssueTag(issues: [.init(reference: "#7")], mergeRequestURL: nil)) { node, _ in
            #expect(node.accessibilityRole?() != .button)
        }
    }

    private func checkPresentation(_ badge: some View) throws {
        var presented = false
        let view = badge
            .boardCardInteraction(title: "Sort results", repositoryPath: "team/app", gitLabURL: nil) {
                Issue.record("Pressing the badge also opened the card")
            }
            .onPreferenceChange(BoardDetailPopoverPresentedKey.self) { presented = $0 }
        try withElement(view) { node, host in
            #expect(node.accessibilityRole?() == .button)
            #expect(!presented)
            try #require(node.accessibilityPerformPress?() == true)
            host.layoutSubtreeIfNeeded()
            #expect(presented)
            try #require(node.accessibilityPerformPress?() == true)
            host.layoutSubtreeIfNeeded()
            #expect(!presented)
        }
    }

    private func withElement(_ view: some View, check: (AnyObject, NSView) throws -> Void) throws {
        let host = NSHostingView(rootView: view.environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: .init(origin: .zero, size: host.fittingSize),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        let center = CGPoint(x: host.bounds.midX, y: host.bounds.midY)
        let point = window.convertPoint(toScreen: host.convert(center, to: nil))
        let node = try #require(host.accessibilityHitTest(point) as AnyObject?)
        try check(node, host)
    }
}
