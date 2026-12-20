import AppKit
import MergeTetherRemote
import SwiftUI
import Testing
@testable import MergeTether

@MainActor
struct BoardBadgePopoverTests {
    @Test func peopleAndRepositoriesUseNativeHelp() throws {
        let person = PersonLabel(person: .init(name: "Alice Example", username: "alice"), showsAvatar: false)
        try withElement(person) { node, _ in
            #expect(node.accessibilityHelp?() == "@alice")
        }
        let reference = BoardMRReferenceLine(iid: 42, projectID: 1, service: .gitLab, repositoryPath: "team/mobile/app")
        try withElement(reference) { node, _ in
            #expect(node.accessibilityHelp?() == "team/mobile/app")
        }
    }

    @Test func theCardAuthorKeepsTheProfileLinkAndItsAccessibilityHint() throws {
        var openedURL: URL?
        let author = BoardCardAuthor(author: .init(id: 1, username: "alice", name: "Alice Example", avatarURL: nil))
            .environment(\.gitLabPersonSourceURL, URL(string: "https://gitlab.example.test/team/app/-/merge_requests/42"))
            .environment(\.openURL, OpenURLAction { url in
                openedURL = url
                return .handled
            })
        try withElement(author) { node, _ in
            #expect(node.accessibilityRole?() == .link)
            #expect(node.accessibilityLabel?()?.contains("@alice") == true)
            #expect(node.accessibilityHelp?() == String(localized: .Board.boardPersonOpenProfile))
            try #require(node.accessibilityPerformPress?() == true)
            #expect(openedURL?.absoluteString == "https://gitlab.example.test/alice")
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
