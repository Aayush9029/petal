import SwiftUI

public extension NSHostingView {
    /// Petal sets the size of its windows. With the default options SwiftUI also resizes the window to its own limits,
    /// and when the window cannot take that size it tries again until the stack overflows.
    convenience init(windowContent: Content) {
        self.init(rootView: windowContent)
        sizingOptions = []
    }
}
