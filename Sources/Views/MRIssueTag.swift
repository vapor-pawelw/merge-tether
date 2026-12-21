import SwiftUI
import MergeTetherRemote

struct MRIssueTag: View {
    let issues: [RemoteMRIssue]
    let mergeRequestURL: URL?
    var body: some View {
        if let primary = issues.first {
            let reference = primary.displayReference(relativeTo: mergeRequestURL).label
            if issues.count > 1 || primary.title?.isEmpty == false || primary.linkURL != nil {
                let label = issues.count == 1 ? reference : "\(reference) +\((issues.count - 1).formatted())"
                BoardBadgePopover {
                    capsule(Text(verbatim: label), icon: "chevron.down", tint: .accentColor)
                        #if os(iOS)
                        .cardMetadataHitArea()
                        #endif
                } popover: {
                    popover
                }
                .accessibilityLabel(issues.count == 1 ? Text(verbatim: reference)
                    : Text(verbatim: "\(reference), ") + Text(.MRIssues.mrIssuesCount(issues.count)))
                .accessibilityIdentifier("mr.issues.list")
            } else {
                capsule(Text(verbatim: reference), tint: .secondary)
                    .accessibilityIdentifier("mr.issues.reference")
            }
        }
    }

    private func capsule(_ label: Text, icon: String? = nil, tint: Color) -> some View {
        HStack(spacing: 3) {
            label.lineLimit(1).truncationMode(.head)
            if let icon {
                Image(systemName: icon).font(.system(size: 7, weight: .semibold)).accessibilityHidden(true)
            }
        }
        .font(.caption2.weight(.semibold))
        .foregroundStyle(tint)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(tint.opacity(0.12), in: Capsule())
        .contentShape(Rectangle())
        .frame(maxWidth: 180)
        .fixedSize(horizontal: true, vertical: false)
    }

    private var popover: some View {
        ViewThatFits(in: .vertical) {
            issueList
            ScrollView { issueList }.scrollBounceBehavior(.basedOnSize)
        }
        .frame(width: 260)
        .frame(maxHeight: 340)
    }

    private var issueList: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(.MRIssues.mrIssuesInScope).font(.callout.weight(.semibold)).accessibilityAddTraits(.isHeader)
            ForEach(Array(issues.enumerated()), id: \.offset) { index, issue in
                if index > 0 { Divider() }
                issueRow(issue)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
    }

    private func issueRow(_ issue: RemoteMRIssue) -> some View {
        let reference = issue.displayReference(relativeTo: mergeRequestURL)
        let label = Text(verbatim: reference.label)
            .fontWeight(.semibold).lineLimit(1).truncationMode(.head)
        return VStack(alignment: .leading, spacing: 2) {
            if let url = issue.linkURL {
                HStack(spacing: 6) {
                    Link(destination: url) { label.foregroundStyle(Color.accentColor) }
                        .buttonStyle(.plain)
                        #if os(iOS)
                        .help(Text(verbatim: reference.projectPath ?? reference.label))
                        #endif
                        .accessibilityIdentifier("mr.issues.link")
                    Spacer(minLength: 0)
                    CopyMergeRequestLinkButton(url: url, placement: .inline)
                }
            } else {
                label.foregroundStyle(.secondary)
                    .accessibilityIdentifier("mr.issues.reference")
            }
            if let path = reference.projectPath {
                Text(verbatim: path).font(.caption.monospaced()).foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            if let title = issue.title {
                Text(verbatim: title).foregroundStyle(.primary)
            }
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
        .multilineTextAlignment(.leading)
        .id(issue)
    }
}
