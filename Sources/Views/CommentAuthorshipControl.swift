import MergeTetherRemote
import SwiftUI

struct CommentAuthorshipControl: View {
    typealias Origin = RemoteDetailNote.Origin

    let selection: Origin?
    let automatic: Origin?
    var isManual = false
    var appGenerated = false
    var onSelect: ((Origin?) -> Void)?

    var body: some View {
        if appGenerated {
            Label(.CommentAuthorship.commentAuthorshipCreatedWithMergeTether, systemImage: "wand.and.stars")
                .font(.caption.weight(.medium))
                .foregroundStyle(Color.purple)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color.purple.opacity(0.09), in: Capsule())
                .help(Text(.CommentAuthorship.commentAuthorshipMergeTetherHelp))
                .accessibilityHint(Text(.CommentAuthorship.commentAuthorshipMergeTetherHelp))
        } else {
            picker
        }
    }

    private var picker: some View {
        StatusFlowLayout(spacing: 8, centerRows: true) {
            Text(.CommentAuthorship.commentAuthorshipQuestion)
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            choiceMenu
            if let onSelect, isManual {
                Button { onSelect(nil) } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        #if os(iOS)
                        .frame(minWidth: 44, minHeight: 44)
                        #else
                        .frame(minWidth: 23, minHeight: 23)
                        #endif
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(Text(.CommentAuthorship.commentAuthorshipAutomatic))
                .accessibilityLabel(Text(.CommentAuthorship.commentAuthorshipAutomatic))
                #if os(iOS)
                .discussionControl()
                #endif
            }
        }
    }

    private var choiceMenu: some View {
        let current = selection.map { title(for: $0, isAutomatic: !isManual && $0 == automatic) }
            ?? Text(.CommentAuthorship.commentAuthorshipChoose)
        return Menu {
            ForEach([Origin.uncertain, .ai, .human], id: \.self) { choice in
                let title = title(for: choice, isAutomatic: choice == automatic)
                Button { onSelect?(choice) } label: {
                    if choice == selection {
                        Label { title } icon: { Image(systemName: "checkmark") }
                    } else {
                        title
                    }
                }
                .accessibilityAddTraits(choice == selection ? .isSelected : [])
            }
        } label: {
            #if os(iOS)
            HStack(spacing: 5) {
                current
                Image(systemName: "chevron.down").imageScale(.small)
            }
            .font(.caption)
            #else
            current
            #endif
        }
        .menuOrder(.fixed)
        .controlSize(.small)
        .fixedSize(horizontal: true, vertical: false)
        .disabled(onSelect == nil)
        .accessibilityLabel(Text(.CommentAuthorship.commentAuthorshipQuestion))
        .accessibilityValue(current)
        #if os(iOS)
        .discussionControl()
        #endif
    }

    private func title(for choice: Origin, isAutomatic: Bool) -> Text {
        let (emoji, name): (String, LocalizedStringResource) = switch choice {
        case .ai: ("✅", .CommentAuthorship.commentAuthorshipYes)
        case .human: ("❌", .CommentAuthorship.commentAuthorshipNo)
        case .uncertain: ("❓", .CommentAuthorship.commentAuthorshipUncertain)
        }
        let title = "\(emoji) \(String(localized: name))"
        return isAutomatic ? Text(.CommentAuthorship.commentAuthorshipAutoResult(title)) : Text(verbatim: title)
    }
}

struct ThreadPublicationMenu: View {
    typealias Preference = RemoteCardAutomation.Preference
    let preference: Preference
    var globallyPaused = false
    var onSelect: ((Preference) -> Void)?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let displayed = globallyPaused ? Preference.off : preference
        return Menu {
            ForEach(Preference.allCases, id: \.self) { choice in
                Button {
                    if choice != preference { onSelect?(choice) }
                } label: {
                    if choice == preference { Label(title(for: choice), systemImage: "checkmark") }
                    else { Text(title(for: choice)) }
                }
            }
        } label: {
            HStack(spacing: 4) {
                if dynamicTypeSize.isAccessibilitySize {
                    Image(systemName: "paperplane")
                } else {
                    Text(.CommentAuthorship.commentAuthorshipThreadPublication)
                    Text(verbatim: "·")
                }
                Text(title(for: displayed))
                    .fontWeight(.medium)
                Image(systemName: "chevron.down")
                    .imageScale(.small)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 5)
            .background(.quaternary, in: Capsule())
            .contentShape(Capsule())
        }
        #if os(macOS)
        .menuStyle(.button)
        .menuIndicator(.hidden)
        #endif
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .disabled(globallyPaused || onSelect == nil)
        .help(Text(globallyPaused ? .CommentAuthorship.commentAuthorshipAutomationPaused
            : .CommentAuthorship.commentAuthorshipThreadPublicationHelp))
        .accessibilityLabel(Text(.CommentAuthorship.commentAuthorshipThreadPublication))
        .accessibilityValue(Text(title(for: displayed)))
        .accessibilityHint(Text(.CommentAuthorship.commentAuthorshipThreadPublicationHelp))
    }

    private func title(for preference: Preference) -> LocalizedStringResource {
        switch preference {
        case .default: .CommentAuthorship.commentAuthorshipThreadDefault
        case .on: .CommentAuthorship.commentAuthorshipThreadOn
        case .off: .CommentAuthorship.commentAuthorshipThreadOff
        }
    }
}
