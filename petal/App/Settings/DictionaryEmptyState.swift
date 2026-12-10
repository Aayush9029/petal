import Shared
import SwiftUI

struct DictionaryEmptyState: View {
    let onAdd: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(SettingsTab.dictionary.fill.opacity(0.12))
                    .frame(width: 112, height: 112)
                SettingsIconTile(symbol: SettingsTab.dictionary.symbol, fill: SettingsTab.dictionary.fill, size: 64)
                    .shadow(color: SettingsTab.dictionary.fill.opacity(0.35), radius: 10, y: 4)
            }
            .padding(.bottom, 4)

            VStack(spacing: 4) {
                Text("No Words")
                    .font(.title3.weight(.semibold))
                Text("Add names that Petal must spell correctly.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)

            Button("Add Word", systemImage: "plus", action: onAdd)
                .settingsGlassButtonStyle(prominent: true)
                .controlSize(.large)
        }
    }
}

#Preview {
    DictionaryEmptyState {}
        .frame(width: 480, height: 400)
}
