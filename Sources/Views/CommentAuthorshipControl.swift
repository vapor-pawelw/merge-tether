import MergeTetherRemote
import SwiftUI

struct CommentAuthorshipControl: View {
    typealias Origin = RemoteDetailNote.Origin

    let selection: Origin?
    let automatic: Origin?
    var isManual = false
    var appGenerated = false
    var onSelect: ((Origin?) -> Void)?
    @Environment(\.locale) private var locale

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
                current.multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                Image(systemName: "chevron.down").imageScale(.small).dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            }
            .font(.caption)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            #else
            current
            #endif
        }
        .menuOrder(.fixed)
        .controlSize(.small)
        #if os(macOS)
        .fixedSize(horizontal: true, vertical: false)
        #endif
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
        var localizedName = name
        localizedName.locale = locale
        let title = "\(emoji) \(String(localized: localizedName))"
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
                        #if os(iOS)
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                        #endif
                } else {
                    Text(.CommentAuthorship.commentAuthorshipThreadPublication)
                    Text(verbatim: "·")
                }
                Text(title(for: displayed))
                    .fontWeight(.medium)
                Image(systemName: "chevron.down")
                    .imageScale(.small)
                    #if os(iOS)
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    #endif
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            #if os(macOS)
            .lineLimit(1)
            #else
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            #endif
            .padding(.horizontal, 7)
            .padding(.vertical, 5)
            .background(.quaternary, in: Capsule())
            .contentShape(Capsule())
            #if os(iOS)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            #endif
        }
        #if os(macOS)
        .menuStyle(.button)
        .menuIndicator(.hidden)
        #endif
        .buttonStyle(.plain)
        #if os(macOS)
        .fixedSize(horizontal: true, vertical: false)
        #endif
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
