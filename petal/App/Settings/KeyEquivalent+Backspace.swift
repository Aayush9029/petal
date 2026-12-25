import SwiftUI

extension KeyEquivalent {
    /// The character that the ⌫ key sends. `KeyEquivalent.delete` is U+0008, which a view's shortcut never receives.
    static let backspace = KeyEquivalent("\u{7F}")
}
