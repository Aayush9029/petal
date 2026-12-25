import Assets
import SwiftUI

struct EmptyStateView<Actions: View>: View {
    let art: Image
    let title: String
    let message: String
    @ViewBuilder var actions: Actions

    var body: some View {
        VStack(spacing: 18) {
            VStack(spacing: 6) {
                art
                    .accessibilityHidden(true)
                    .padding(.bottom, 12)
                Text(title)
                    .font(.title3.weight(.semibold))
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            .accessibilityElement(children: .combine)

            actions
        }
        .frame(maxWidth: 380)
    }
}

extension EmptyStateView where Actions == EmptyView {
    init(art: Image, title: String, message: String) {
        self.init(art: art, title: title, message: message) { EmptyView() }
    }

    static func search(_ query: String) -> Self {
        Self(
            art: .emptySearch,
            title: "No Results for “\(query)”",
            message: "Check the spelling or try a different search."
        )
    }
}

#Preview {
    HStack {
        EmptyStateView(art: .emptyRecordings, title: "No Recordings", message: "Your saved recordings will appear here.")
        EmptyStateView<EmptyView>.search("zebra")
    }
    .padding(40)
}
