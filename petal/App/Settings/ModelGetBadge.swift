import SwiftUI

/// Fixed colors, because glass dims `.primary` to a gray that looks disabled.
struct ModelGetBadge: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Label("Get", systemImage: "arrow.down")
            .font(.caption.weight(.semibold))
            .foregroundStyle(colorScheme == .dark ? Color.black : .white)
            .padding(.horizontal, 10)
            .frame(height: 22)
            .background(colorScheme == .dark ? Color.white : .black, in: .capsule)
    }
}

#Preview {
    ModelGetBadge()
        .padding()
}
