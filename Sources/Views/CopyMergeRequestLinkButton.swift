import Accessibility
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct MergeRequestLinkCopyFeedback {
    private(set) var confirmationID: UUID?

    #if os(macOS)
    mutating func copy(_ url: URL, to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        confirmationID = pasteboard.setString(url.absoluteString, forType: .string) ? UUID() : nil
    }
    #else
    mutating func copy(_ url: URL, to pasteboard: UIPasteboard) {
        pasteboard.url = url
        confirmationID = UUID()
    }
    #endif

    mutating func dismiss(_ id: UUID) {
        if confirmationID == id { confirmationID = nil }
    }
}

struct CopyMergeRequestLinkButton: View {
    enum Placement {
        case menu, inline
        #if os(macOS)
        case header
        #endif
    }

    let url: URL
    var placement: Placement = .menu
    @State private var feedback = MergeRequestLinkCopyFeedback()

    var body: some View {
        Group {
            switch placement {
            case .menu:
                Button(action: copy) {
                    Label { Text(.CommandCenter.commandCenterCopyLink) } icon: { Image(systemName: "link") }
                }
            case .inline:
                inlineButton
            #if os(macOS)
            case .header:
                headerButton
            #endif
            }
        }
        .onDisappear { feedback = MergeRequestLinkCopyFeedback() }
        .task(id: feedback.confirmationID) {
            guard placement != .menu, let id = feedback.confirmationID else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            feedback.dismiss(id)
        }
    }

    private var inlineButton: some View {
        Button(action: copy) {
            HStack(spacing: 4) {
                if feedback.confirmationID != nil {
                    Text(.CommandCenter.commandCenterLinkCopied)
                        .font(.caption.weight(.medium))
                        .accessibilityHidden(true)
                }
                Image(systemName: feedback.confirmationID == nil ? "link" : "checkmark")
                    .font(.system(size: 12, weight: .medium))
                    #if os(macOS)
                    .frame(width: 24, height: 24)
                    #else
                    .frame(width: 44, height: 44)
                    #endif
            }
            .foregroundStyle(feedback.confirmationID == nil ? Color.secondary : Color.accentColor)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        #if os(macOS)
        .boardHeaderControlHover()
        #endif
        .help(Text(.CommandCenter.commandCenterCopyLink))
        .accessibilityLabel(Text(.CommandCenter.commandCenterCopyLink))
        .accessibilityValue(feedback.confirmationID == nil
            ? Text(verbatim: "") : Text(.CommandCenter.commandCenterLinkCopied))
        .accessibilityIdentifier("mr.issues.copy-link")
    }

    #if os(macOS)
    private var headerButton: some View {
        Button(action: copy) {
            BoardCardActionIcon(systemName: "link")
                .foregroundStyle(feedback.confirmationID == nil ? Color.secondary : Color.accentColor)
        }
        .buttonStyle(.plain)
        .boardHeaderControlHover()
        .help(Text(.CommandCenter.commandCenterCopyLink))
        .accessibilityLabel(Text(.CommandCenter.commandCenterCopyLink))
        .overlay(alignment: .bottomTrailing) {
            if feedback.confirmationID != nil {
                Text(.CommandCenter.commandCenterLinkCopied)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                    .shadow(color: .black.opacity(0.16), radius: 4, y: 2)
                    .fixedSize()
                    .alignmentGuide(.bottom) { $0[.top] - 4 }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
    #endif

    private func copy() {
        feedback.copy(url, to: .general)
        if feedback.confirmationID != nil {
            AccessibilityNotification.Announcement(String(localized: .CommandCenter.commandCenterLinkCopied)).post()
        }
    }
}
