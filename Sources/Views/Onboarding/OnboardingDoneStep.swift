import SwiftUI

struct OnboardingDoneStep: View {
    let needsConnection: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(.Onboarding.onboardingDoneTitle)
                .font(.title3.weight(.semibold))

            Text(needsConnection ? .Settings.settingsServicesDoneLater : .Onboarding.onboardingDoneBody)
                .foregroundStyle(.secondary)

            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 64))
                .foregroundStyle(.green)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.top, 12)
        }
    }
}
