import SwiftUI

struct HistoryTranscriptText: View {
    private static let collapsedLines = 4

    let text: String
    @State private var isTruncated = false
    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(text)
                .lineLimit(isExpanded ? nil : Self.collapsedLines)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background { truncationProbe }
                .overlay { ContextMenuPassthrough() }

            if isTruncated {
                Button(isExpanded ? "Show Less" : "Show More") {
                    withAnimation(.snappy(duration: 0.2)) { isExpanded.toggle() }
                }
                .buttonStyle(.plain)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tint)
            }
        }
        .font(.subheadline)
    }

    @ViewBuilder
    private var truncationProbe: some View {
        if !isExpanded, !isTruncated {
            ViewThatFits(in: .vertical) {
                Text(text)
                    .fixedSize(horizontal: false, vertical: true)
                    .hidden()
                Color.clear
                    .onAppear { isTruncated = true }
            }
            .accessibilityHidden(true)
        }
    }
}

#Preview {
    VStack(alignment: .leading, spacing: 20) {
        HistoryTranscriptText(text: "Sounds good, see you at six.")
        HistoryTranscriptText(text: String(repeating: "Move the design review to Thursday at two. ", count: 12))
    }
    .frame(width: 440)
    .padding()
}
