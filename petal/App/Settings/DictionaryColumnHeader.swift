import SwiftUI

struct DictionaryColumnHeader: View {
    var body: some View {
        HStack(spacing: 10) {
            Text("Heard")
                .frame(maxWidth: .infinity, alignment: .leading)
            Color.clear
                .frame(width: 12, height: 1)
            Text("Written As")
                .frame(maxWidth: .infinity, alignment: .leading)
            Color.clear
                .frame(width: DictionaryLayout.accessoryWidth, height: 1)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
        .padding(.leading, 14)
        .padding(.trailing, DictionaryLayout.trailingInset)
        .accessibilityHidden(true)
    }
}
