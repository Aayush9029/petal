import SwiftUI

struct DictionaryRowHighlight: ViewModifier {
    let isActive: Bool
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content
            .background(.black.opacity(isActive ? (colorScheme == .dark ? 0.22 : 0.05) : 0))
            .animation(.easeOut(duration: 0.12), value: isActive)
    }
}

extension View {
    func dictionaryRowHighlight(_ isActive: Bool) -> some View {
        modifier(DictionaryRowHighlight(isActive: isActive))
    }
}
