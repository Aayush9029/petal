import SwiftUI

/// Lies over a view and takes only its right clicks, to show the `contextMenu` around it.
/// Selectable text would show its own Cut, Copy and Paste menu, and a glass container would drop the click.
struct ContextMenuPassthrough: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { PassthroughView() }
    func updateNSView(_ view: NSView, context: Context) {}

    private final class PassthroughView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent else { return nil }
            let isRightClick = event.type == .rightMouseDown
                || (event.type == .leftMouseDown && event.modifierFlags.contains(.control))
            return isRightClick ? super.hitTest(point) : nil
        }

        override func rightMouseDown(with event: NSEvent) { passOn(event) }
        override func mouseDown(with event: NSEvent) { passOn(event) }

        private func passOn(_ event: NSEvent) {
            var ancestor = superview
            while let view = ancestor, view.menu(for: event) == nil {
                ancestor = view.superview
            }
            ancestor?.rightMouseDown(with: event)
        }
    }
}
