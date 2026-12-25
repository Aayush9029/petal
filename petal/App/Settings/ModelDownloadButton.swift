import SwiftUI

struct ModelDownloadButton: View {
    let title: String
    let symbol: String
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(title, systemImage: symbol, action: action)
            .labelStyle(.iconOnly)
            .buttonStyle(.plain)
            .font(.system(size: 8, weight: .bold))
            .frame(width: 22, height: 22)
            .background(Color.primary.opacity(isHovering ? 0.16 : 0.08), in: .circle)
            .contentShape(.circle)
            .help(title)
            .onHover { isHovering = $0 }
            .animation(.easeOut(duration: 0.12), value: isHovering)
    }
}

#Preview {
    HStack {
        ModelDownloadButton(title: "Pause", symbol: "pause.fill") {}
        ModelDownloadButton(title: "Cancel", symbol: "xmark") {}
    }
    .padding()
}
