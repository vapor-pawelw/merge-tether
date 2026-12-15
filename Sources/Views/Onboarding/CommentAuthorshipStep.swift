import SwiftUI

struct CommentAuthorshipStep: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(.Onboarding.onboardingCommentAuthorshipTitle)
                        .font(.title3.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text(.Onboarding.onboardingCommentAuthorshipTry)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                CommentAuthorshipExample()

                VStack(alignment: .leading, spacing: 8) {
                    detail(.Onboarding.onboardingCommentAuthorshipReuse, icon: "checkmark.circle")
                    detail(.Onboarding.onboardingCommentAuthorshipContext, icon: "chart.bar")
                    detail(.CommentAuthorship.commentAuthorshipThreadPublicationHelp, icon: "paperplane")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func detail(_ message: LocalizedStringResource, icon: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .frame(width: 18)
                .accessibilityHidden(true)
            Text(message)
        }
        .font(.callout)
        .foregroundStyle(.secondary)
    }
}

/// Keep both menus local to the example, including when setup runs without an account.
struct CommentAuthorshipExample: View {
    @State private var authorship: CommentAuthorshipControl.Origin = .ai
    @State private var publication: ThreadPublicationMenu.Preference = .default

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                PersonLabel(person: .init(name: String(localized: .Onboarding.onboardingCommentAuthorshipAuthor),
                                          username: nil), avatarSize: 18)
                    .font(.callout.weight(.semibold))
                Spacer(minLength: 4)
                ThreadPublicationMenu(preference: publication) { publication = $0 }
            }
            Text(.Onboarding.onboardingCommentAuthorshipComment)
                .fixedSize(horizontal: false, vertical: true)
            CommentAuthorshipControl(selection: authorship, automatic: .ai) { authorship = $0 ?? .ai }
        }
        .padding(12)
        .background(Color.secondary.opacity(0.035), in: .rect(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10).strokeBorder(Color.secondary.opacity(0.1), lineWidth: 0.5)
        }
        .accessibilityElement(children: .contain)
    }
}
