import SwiftUI

struct PermissionCalloutRow: View {
    let title: String
    let systemImage: String
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 18)
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .bold))
                    .opacity(0.7)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
            .background(Color.accentColor.gradient, in: .rect(cornerRadius: 10))
            .brightness(isHovering ? 0.08 : 0)
            .contentShape(.rect(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .animation(.easeOut(duration: 0.14), value: isHovering)
        .onHover { isHovering = $0 }
    }
}

#Preview {
    VStack(spacing: 6) {
        PermissionCalloutRow(title: "Allow Microphone Access", systemImage: "mic.fill") {}
        PermissionCalloutRow(title: "Turn On Accessibility", systemImage: "hand.raised.fill") {}
    }
    .padding(8)
    .frame(width: 312)
}
