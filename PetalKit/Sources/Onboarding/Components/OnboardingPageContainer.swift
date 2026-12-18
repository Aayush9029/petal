import SwiftUI

struct OnboardingPageContainer<Content: View>: View {
    var showsBack = false
    var backAction: () -> Void
    var primaryTitle: String
    var primaryDisabled = false
    var primaryAction: () -> Void
    @ViewBuilder var content: Content

    @State private var showsFooter = false

    var body: some View {
        VStack(spacing: 0) {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 40)
                .padding(.top, 20)
            footer
                .padding(20)
        }
        .onAppear { showsFooter = true }
    }

    private var footer: some View {
        HStack {
            if showsBack {
                OnboardingBackButton(action: backAction)
                    .transition(.opacity)
            }
            Spacer()
            Button(primaryTitle, action: primaryAction)
                .buttonStyle(OnboardingPrimaryButtonStyle())
                .opacity(primaryDisabled ? 0.35 : 1)
                .disabled(primaryDisabled)
        }
        .animation(.smooth(duration: 0.25), value: primaryTitle)
        .animation(.smooth(duration: 0.25), value: primaryDisabled)
        .animation(.smooth(duration: 0.25), value: showsBack)
        .opacity(showsFooter ? 1 : 0)
        .animation(.easeOut(duration: 0.4).delay(0.7), value: showsFooter)
    }
}

#Preview("Welcome") {
    OnboardingView(model: .makePreview(page: .welcome))
}
