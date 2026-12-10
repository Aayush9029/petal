import SwiftUI

struct DictionaryColumnHeader: View {
    var body: some View {
        HStack(spacing: 10) {
            Text("Heard")
                .frame(maxWidth: .infinity, alignment: .leading)
            Color.clear
                .frame(width: 12, height: 1)
            Text("Written")
                .frame(maxWidth: .infinity, alignment: .leading)
            Color.clear
                .frame(width: 16, height: 1)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .accessibilityHidden(true)
    }
}
