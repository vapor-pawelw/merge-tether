import SwiftUI
import MergeTetherRemote

struct MRDependencyBadge: View {
    let dependencies: RemoteMRDependencies
    var requestURL: URL? = nil

    private var stackMembers: [RemoteMRDependencies.StackMember] { dependencies.stackMembers ?? [] }

    private var stackTitle: LocalizedStringResource? {
        if let position = dependencies.stackPosition { return .MRDependencies.mrDependenciesStackPosition(position) }
        return stackMembers.isEmpty ? nil : .MRDependencies.mrDependenciesStack
    }

    private var isBlocked: Bool { dependencies.predecessors.contains(where: \.isCurrent) }

    var body: some View {
        if stackTitle != nil || !dependencies.predecessors.isEmpty || dependencies.hasHiddenDependency == true {
            BoardBadgePopover {
                #if os(iOS)
                badgeLabel.cardMetadataHitArea()
                #else
                badgeLabel
                #endif
            } popover: {
                popover
            }
            .accessibilityIdentifier("mr.dependencies.badge")
            #if os(macOS)
            .help(help)
            #endif
        }
    }

    private var badgeLabel: some View {
        let tint: Color = isBlocked ? .red : (stackTitle == nil ? .orange : .accentColor)
        return Text(stackTitle ?? (isBlocked ? .Board.boardCompactBlocked : .MRDependencies.mrDependenciesBadge))
            .font(.caption2.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 5).padding(.vertical, 2)
            .background(tint.opacity(0.12), in: Capsule())
            .fixedSize()
    }

    private var help: Text {
        if dependencies.stackPosition != nil { return Text(.MRDependencies.mrDependenciesPositionHelp) }
        if let stackTitle { return Text(stackTitle) }
        return dependencies.notice.map { Text(verbatim: $0) }
            ?? Text(isBlocked ? .MergeActions.mergeActionsDependencies : .MRDependencies.mrDependenciesLastKnown)
    }

    private var popover: some View {
        ViewThatFits(in: .vertical) {
            sections
            ScrollView { sections }.scrollBounceBehavior(.basedOnSize)
        }
        .frame(width: 280)
        .frame(maxHeight: 340)
    }

    private var sections: some View {
        let predecessors = dependencies.predecessors.filter {
            stackMembers.isEmpty || $0.sources?.contains(.gitLab) != false
        }
        return VStack(alignment: .leading, spacing: 12) {
            if let stackTitle {
                VStack(alignment: .leading, spacing: 6) {
                    heading(stackTitle)
                    Text(.MRDependencies.mrDependenciesStackExplanation)
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(stackMembers, id: \.url) { member in
                        requestRow(reference: member.reference, title: member.title, url: member.url,
                            isCurrentRequest: member.isCurrentRequest)
                    }
                }
            }
            if !predecessors.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    heading(.MRDependencies.mrDependenciesBadge)
                    ForEach(predecessors, id: \.url) { predecessor in
                        VStack(alignment: .leading, spacing: 2) {
                            requestRow(reference: predecessor.reference, title: predecessor.title, url: predecessor.url)
                            Text(verbatim: description(of: predecessor))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if let notice = dependencies.notice {
                Text(verbatim: notice).font(.caption).foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
    }

    private func heading(_ title: LocalizedStringResource) -> some View {
        Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder
    private func requestRow(reference: String, title: String, url: URL, isCurrentRequest: Bool = false) -> some View {
        let text = Text(verbatim: "\(reference) \(title)")
            .font(.callout.weight(isCurrentRequest ? .semibold : .regular))
            .multilineTextAlignment(.leading)
        let scheme = url.scheme?.lowercased()
        if let requestURL, let host = requestURL.host, ["http", "https"].contains(scheme ?? ""),
           scheme == requestURL.scheme?.lowercased(), url.host == host, url.port == requestURL.port,
           url.user == nil, url.password == nil {
            Link(destination: url) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    text
                    Image(systemName: "arrow.up.right").font(.caption2).accessibilityHidden(true)
                }
                .foregroundStyle(Color.accentColor)
                #if os(iOS)
                .frame(minHeight: 44, alignment: .leading)
                #endif
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, isCurrentRequest ? 6 : 0)
                .padding(.vertical, isCurrentRequest ? 3 : 0)
                .background(Color.accentColor.opacity(isCurrentRequest ? 0.12 : 0), in: RoundedRectangle(cornerRadius: 5))
            }
            .accessibilityAddTraits(isCurrentRequest ? .isSelected : [])
        } else {
            text.accessibilityAddTraits(isCurrentRequest ? .isSelected : [])
        }
    }

    private func description(of predecessor: RemoteMRPredecessor) -> String {
        var reasons: [LocalizedStringResource] = (predecessor.sources ?? []).map { source in
            switch source {
            case .stack: .MRDependencies.mrDependenciesEarlierInStack
            case .gitLab: .MRDependencies.mrDependenciesExplicitGitLab
            }
        }
        if reasons.isEmpty { reasons.append(.MRDependencies.mrDependenciesSourceUnavailable) }
        if !predecessor.isCurrent { reasons.append(.MRDependencies.mrDependenciesLastKnown) }
        return reasons.map { String(localized: $0) }.joined(separator: " · ")
    }
}
