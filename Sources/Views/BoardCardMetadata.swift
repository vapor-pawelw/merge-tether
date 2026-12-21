import SwiftUI

extension EnvironmentValues {
    @Entry var showsRepositoryService = false
}

struct BoardCardTitle: View {
    let title: String
    let repositoryPath: String
    var font: Font = .callout.weight(.semibold)
    var titleColor: Color = .primary

    var body: some View {
        Text(verbatim: title)
            .font(font).foregroundStyle(titleColor)
            .multilineTextAlignment(.leading)
            .lineLimit(2)
            .truncationMode(.tail)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(Text(verbatim: "\(title)\n\(repositoryPath)"))
    }
}

struct BoardCardActionIcon: View {
    let systemName: String

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 12, weight: .medium))
            .frame(width: 24, height: 24)
            .contentShape(Rectangle())
    }
}

struct BoardMRReferenceLine: View {
    let iid: Int?
    let projectID: Int
    let service: CodeHost
    var repositoryPath = ""
    var dependencies: MergeRequestDependencySummary?
    var contentOpacity = 1.0
    var draftTint: Color? = nil

    @ViewBuilder var body: some View {
        let reference = MRDependencyRow(summary: dependencies, projectID: projectID, service: service, iid: iid,
            repositoryPath: repositoryPath, contentOpacity: contentOpacity)
        if let draftTint {
            HStack(alignment: .lastTextBaseline, spacing: 6) {
                reference
                BoardDraftBadge(tint: draftTint)
            }
        } else {
            reference
        }
    }
}

struct BoardDraftBadge: View {
    var tint: Color = .secondary

    var body: some View {
        Text(.Menu.menuMrDraftBadge)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 5).padding(.vertical, 2)
            .background(tint.opacity(0.1), in: Capsule())
            .fixedSize()
    }
}

struct BoardCardAuthor: View {
    let author: Todo.Author
    var assignees: [Todo.Author] = []
    var roleLabel: LocalizedStringResource? = .ReviewingContext.reviewingAuthorLabel
    var contentOpacity = 1.0

    private var accessibilityLabel: Text {
        let identity = Text(verbatim: author.person.accessibilityName ?? author.username)
        guard let roleLabel else { return identity }
        return Text(roleLabel) + Text(verbatim: ": ") + identity
    }

    var body: some View {
        HStack(spacing: 6) {
            PersonLabel(person: author.person, contentOpacity: contentOpacity)
                .font(.caption)
                .accessibilityLabel(accessibilityLabel)
            if !assignees.isEmpty {
                BoardAssigneesBadge(assignees: assignees.map(\.person), contentOpacity: contentOpacity)
            }
        }
    }
}

struct MRRepositoryPreview: View {
    let path: String
    let dependencyHelp: Text?

    var body: some View {
        RepositoryPreviewLayout {
            VStack(alignment: .leading, spacing: 8) {
                if !path.isEmpty {
                    Text(verbatim: path).font(.callout.monospaced())
                }
                if let dependencyHelp { dependencyHelp.font(.callout) }
            }
        }
        .foregroundStyle(.primary)
        .padding(12)
        .textSelection(.enabled)
    }
}

/// A popover asks for an ideal size without a width. Measure wrapped text at its display width.
private struct RepositoryPreviewLayout: Layout {
    private let textProposal = ProposedViewSize(width: 360, height: nil)

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews.first?.sizeThatFits(textProposal) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: textProposal)
    }
}

/// One wrapping line keeps the repository, MR number and predecessor links together.
struct MRDependencyRow: View {
    @Environment(\.showsRepositoryService) private var showsRepositoryService
    @State private var hover = BoardHoverPopoverState()
    let summary: MergeRequestDependencySummary?
    let projectID: Int
    let service: CodeHost
    var iid: Int? = nil
    var repositoryPath = ""
    var contentOpacity = 1.0

    private var repositoryName: String {
        repositoryPath.split(separator: "/").last.map(String.init) ?? repositoryPath
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            let help = dependencyHelp
            reference
                .contentShape(Rectangle())
                .onHover { hover.overLabel = $0 && (!repositoryPath.isEmpty || help != nil) }
                .boardHoverPopover(state: $hover) {
                    MRRepositoryPreview(path: repositoryPath, dependencyHelp: help)
                }
            if let notice = summary?.notice {
                Text(verbatim: notice).font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .opacity(contentOpacity)
            }
        }
    }

    @ViewBuilder private var reference: some View {
        if let iid, summary?.predecessors.isEmpty != false {
            let numberLabel = service == .gitHub ? Text(verbatim: "#\(iid)") : Text(.Board.boardMergeRequestNumber(iid))
            let pathLabel = CodeHostGlyph.repositoryAccessibilityLabel(repositoryPath,
                service: showsRepositoryService ? service : nil)
            referenceLine(Text(verbatim: "\(service.numberPrefix)\(iid)"))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(repositoryPath.isEmpty ? numberLabel : Text("\(pathLabel), \(numberLabel)"))
        } else {
            let description = description
            if !description.characters.isEmpty || !repositoryName.isEmpty {
                referenceLine(Text(description), hasReference: !description.characters.isEmpty)
                    .accessibilityHint(referenceHelp)
            }
        }
    }

    private func referenceLine(_ reference: Text, hasReference: Bool = true) -> some View {
        let repository = Text(verbatim: repositoryName).foregroundStyle(Color.accentColor)
        let separator = Text(verbatim: repositoryName.isEmpty || !hasReference ? "" : " ")
        let reference = reference.monospacedDigit().foregroundStyle(.secondary)
        return HStack(alignment: .firstTextBaseline, spacing: 4) {
            if showsRepositoryService && !repositoryName.isEmpty { CodeHostGlyph(service: service) }
            Text("\(repository)\(separator)\(reference)")
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
                .opacity(contentOpacity)
        }
    }

    private var referenceHelp: Text {
        let path = Text(verbatim: repositoryPath)
        guard let dependencyHelp else { return path }
        return repositoryPath.isEmpty ? dependencyHelp : Text("\(path)\n\(dependencyHelp)")
    }

    private var dependencyHelp: Text? {
        let references = summary?.predecessors.map { "\($0.title)\n\($0.url.gitLabProjectPath)" } ?? []
        let paths = references.joined(separator: "\n")
        if let position = summary?.stackPosition {
            let positionLabel = Text(.MRDependencies.mrDependenciesStackPosition(position))
            let positionHelp = Text(.MRDependencies.mrDependenciesPositionHelp)
            let pathsLabel = Text(verbatim: paths.isEmpty ? "" : "\n" + paths)
            return Text("\(positionLabel)\n\(positionHelp)\(pathsLabel)")
        }
        return paths.isEmpty ? nil : Text(verbatim: paths)
    }

    private var description: AttributedString {
        var text = AttributedString()
        guard let summary else { return text }
        if let iid {
            text = AttributedString("\(service.numberPrefix)\(iid)")
        } else if let position = summary.stackPosition {
            text = AttributedString(String(localized: .MRDependencies.mrDependenciesStackPosition(position)))
        }
        if !summary.predecessors.isEmpty {
            if iid != nil { text += AttributedString(", ") }
            else if summary.stackPosition != nil { text += AttributedString(" · ") }
            text += AttributedString(String(localized: iid == nil ? .MRDependencies.mrDependenciesAfter : .MRDependencies.mrDependenciesAfterInline) + " ")
            for (index, predecessor) in summary.predecessors.enumerated() {
                if index > 0 { text += AttributedString(", ") }
                var reference = predecessor.reference(relativeTo: projectID)
                if !predecessor.isCurrent { reference += " (\(String(localized: .MRDependencies.mrDependenciesLastKnown)))" }
                var link = AttributedString(reference)
                link.link = predecessor.url
                text += link
            }
        }
        return text
    }
}

extension MergeRequestDependencySummary {
    var hasPresentation: Bool { stackPosition != nil || !predecessors.isEmpty || !issues.isEmpty }

    var notice: String? {
        var messages: [LocalizedStringResource] = []
        if issues.contains(.dependenciesUnavailable) { messages.append(.MRDependencies.mrDependenciesUnavailable) }
        else if issues.contains(.hiddenDependency) { messages.append(.MRDependencies.mrDependenciesHidden) }
        if issues.contains(.stackUnavailable), !issues.contains(.dependenciesUnavailable) {
            messages.append(.MRDependencies.mrDependenciesStackUnavailable)
        }
        if issues.contains(.stackAmbiguous) { messages.append(.MRDependencies.mrDependenciesStackAmbiguous) }
        else if issues.contains(.stackIncomplete) { messages.append(.MRDependencies.mrDependenciesStackIncomplete) }
        return messages.isEmpty ? nil : messages.map { String(localized: $0) }.joined(separator: " · ")
    }
}
