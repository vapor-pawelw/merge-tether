import AppKit
import MergeTetherRemote
import SwiftUI
import Testing
@testable import MergeTether

@MainActor
struct BoardBadgePopoverTests {
    @Test func pressingTheRepositoryTogglesItsPreviewWithoutOpeningTheCard() throws {
        let reference = BoardMRReferenceLine(iid: nil, projectID: 1, service: .gitLab, repositoryPath: "team/mobile/app")
        try checkPresentation(reference)
        try withElement(reference) { node, _ in
            #expect(node.accessibilityLabel?() == "team/mobile/app")
            #expect(node.accessibilityHelp?() == String(localized: .Remote.remoteShowRepositoryPath))
        }
    }

    @Test(arguments: MergeTetherRemote.CodeHost.allCases)
    func onlyTheRepositoryNameOpensThePreview(_ service: MergeTetherRemote.CodeHost) throws {
        let reference = BoardMRReferenceLine(iid: 42, projectID: 1, service: service, repositoryPath: "team/mobile/app")
        try withElement(reference, xFraction: 0.2) { node, _ in
            #expect(node.accessibilityRole?() == .button)
            #expect(node.accessibilityLabel?() == "team/mobile/app")
        }
        try withElement(reference, xFraction: 0.85) { node, _ in
            #expect(node.accessibilityRole?() != .button)
        }
        try withElement(BoardMRReferenceLine(iid: 42, projectID: 1, service: service)) { node, _ in
            #expect(node.accessibilityRole?() != .button)
        }
    }

    @Test func aDependencyWithoutARepositoryKeepsItsOwnDetailsButton() throws {
        let request = try MRDependencyPresentationTests().request(42)
        let predecessor = try MRDependencyPresentationTests().request(41, title: "Sort results")
        let dependencies = MergeRequestDependencySummary(request: request,
            stack: .init(requests: [request], defaultBranch: "main"),
            dependencies: .init(requests: [predecessor], hasHiddenDependency: false))
        let row = MRDependencyRow(summary: dependencies, projectID: request.projectID, service: .gitLab)
        try withElement(row, xFraction: 0.94) { node, _ in
            #expect(node.accessibilityRole?() == .button)
            #expect(node.accessibilityHelp?()?.contains(predecessor.title) == true)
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

    @Test func aNameWithoutAnAvatarStillOpensThePersonPreview() throws {
        let person = PersonLabel(person: .init(name: nil, username: "alice"), showsAvatar: false, showsHandleWhenUnnamed: true)
        try checkPresentation(person)
        try withElement(person) { node, _ in
            #expect(node.accessibilityLabel?()?.contains("alice") == true)
            #expect(node.accessibilityHelp?() == String(localized: .Board.boardPersonUsernameHint))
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
            #expect(!presented)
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
            #expect(node.accessibilityLabel?() == String(localized: .Board.boardCompactBlocked))
            #expect(node.accessibilityHelp?() == String(localized: .MergeActions.mergeActionsDependencies))
        }
    }

    @Test func firstRequestInAStackStillHasAClickablePositionBadge() throws {
        let badge = MRDependencyBadge(dependencies: .init(stackPosition: "1/3"))
        try withElement(badge) { node, _ in
            #expect(node.accessibilityLabel?() == String(localized: .MRDependencies.mrDependenciesStackPosition("1/3")))
        }
        try checkPresentation(badge)
    }

    @Test func aStackWithKnownMembersAndNoPositionStillHasAClickableBadge() throws {
        let url = try #require(URL(string: "https://github.example.test/team/app/pull/42"))
        let current = RemoteMRDependencies.StackMember(reference: "#42", title: "Sort results",
            url: url, isCurrentRequest: true)
        let badge = MRDependencyBadge(dependencies: .init(stackMembers: [current]), requestURL: url)
        try withElement(badge) { node, _ in
            #expect(node.accessibilityLabel?() == String(localized: .MRDependencies.mrDependenciesStack))
        }
        try checkPresentation(badge)
    }

    @Test func aStackWarningOnItsOwnDoesNotCreateADependenciesBadge() {
        let badge = MRDependencyBadge(dependencies: .init(notice: "Stack unavailable"))
        #expect(NSHostingView(rootView: badge).fittingSize == .zero)
    }

    @Test func pressingABadgeTogglesItsPopoverWithoutOpeningTheCard() throws {
        try checkPresentation(BoardAssigneesBadge(assignees: [.init(name: "Alice", username: "alice")]))
        try checkPresentation(MRIssueTag(issues: [.init(reference: "#7", title: "Sort results")], mergeRequestURL: nil))
        try checkPresentation(MRDependencyBadge(dependencies: .init(notice: "Dependency is inaccessible",
            hasHiddenDependency: true)))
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

    @Test(arguments: [0.12, 0.5, 0.88])
    func pressingATimelineStepTogglesOnlyItsPopover(_ position: CGFloat) throws {
        var style = RemoteCardStepStyle(phase: .active, badge: "Codex", replaces: [.status])
        let steps = ["Discussion changed", "Code review in progress", "Check result"]
        let plain = MRCardTimeline(steps: steps, current: 1, style: style, startedAt: nil).frame(width: 440)
        style.stepDetails = steps.map { .init(title: $0, explanation: "Context") }
        let interactive = MRCardTimeline(steps: steps, current: 1, style: style, startedAt: nil).frame(width: 440)
        #expect(NSHostingView(rootView: plain).fittingSize == NSHostingView(rootView: interactive).fittingSize)
        try checkPresentation(interactive, xFraction: position)
    }

    @Test func pressingTheCommentPreviewOpensTheReplyEvenWhenItContainsALink() throws {
        let info = RemoteCardStepDetail(title: "1 new comment", comments: [
            .init(noteID: 47, author: "Max", label: "Reply to you", excerpt: "**Done** [link](https://example.test/)")
        ])
        var opened: [Int?] = []
        let popover = MRCardStepPopover(info: info) { opened.append($0) }.frame(width: 350)
        try withElement(popover, yFraction: 0.65) { node, _ in
            #expect(node.accessibilityRole?() == .button)
            try #require(node.accessibilityPerformPress?() == true)
        }
        #expect(opened == [47])
    }

    @Test func aStepWithoutExcerptsOpensAllDiscussionsWithoutSelectingANote() throws {
        let info = RemoteCardStepDetail(title: "1 new comment", showsDiscussions: true)
        var opened: [Int?] = []
        let popover = MRCardStepPopover(info: info) { opened.append($0) }.frame(width: 350)
        try withElement(popover, xFraction: 0.16, yFraction: 0.66) { node, _ in
            #expect(node.accessibilityRole?() == .button)
            try #require(node.accessibilityPerformPress?() == true)
        }
        #expect(opened == [nil])
    }

    private func checkPresentation(_ badge: some View, xFraction: CGFloat = 0.5) throws {
        var presented = false
        let view = badge
            .boardCardInteraction(title: "Sort results", repositoryPath: "team/app", gitLabURL: nil) {
                Issue.record("Pressing the badge also opened the card")
            }
            .onPreferenceChange(BoardDetailPopoverPresentedKey.self) { presented = $0 }
        try withElement(view, xFraction: xFraction) { node, host in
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

    private func withElement(_ view: some View, xFraction: CGFloat = 0.5, yFraction: CGFloat = 0.5,
                             check: (AnyObject, NSView) throws -> Void) throws {
        let host = NSHostingView(rootView: view.environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: .init(origin: .zero, size: host.fittingSize),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        let target = CGPoint(x: host.bounds.width * xFraction, y: host.bounds.height * (host.isFlipped ? yFraction : 1 - yFraction))
        let point = window.convertPoint(toScreen: host.convert(target, to: nil))
        let node = try #require(host.accessibilityHitTest(point) as AnyObject?)
        try check(node, host)
    }
}
