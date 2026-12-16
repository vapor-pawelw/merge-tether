import SwiftUI

/// Only the text changes. The enclosing settings page owns validation and saving.
struct SettingsPromptHeader: View {
    let title: Text
    @Binding var text: String
    let defaultText: String

    static func action(_ prompt: Binding<AutomaticActionPrompt>, title: LocalizedStringResource) -> Self {
        Self(title: Text(title), text: prompt.criteria, defaultText: AutomaticActionPrompt().criteria)
    }

    static func commentAssessment(_ draft: Binding<AutomationSettings>) -> Self {
        Self(title: Text(.PublicationPolicy.publicationAiCommentCriteriaHelp).font(.caption).foregroundStyle(.secondary),
             text: draft.aiCommentCriteria, defaultText: AICommentOriginAssessor.criteriaInstructions)
    }

    static func reviewFilter(_ draft: Binding<IncomingReviewFilterSettings>) -> Self {
        Self(title: Text(.ReviewIntake.reviewIntakeCriteria),
             text: draft.criteria, defaultText: IncomingReviewFilterSettings().criteria)
    }

    var isDefault: Bool { text == defaultText }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            title
            Spacer(minLength: 0)
            Button(action: restoreDefault) {
                Label(defaultText.isEmpty ? .AutomationProfiles.clearCriteria : .AutomationProfiles.restorePrompt,
                      systemImage: "arrow.counterclockwise")
            }
            .controlSize(.small)
            .fixedSize()
            .disabled(isDefault)
        }
    }

    func restoreDefault() {
        text = defaultText
    }
}
