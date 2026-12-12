import AppKit
@preconcurrency @testable import KeyboardShortcuts
import Testing

@MainActor
@Suite(.serialized)
struct RecorderContainerViewTests {
    @Test
    func `hot keys pause while the paste recorder has focus and come back when focus moves on`() {
        defer { KeyboardShortcuts.isPaused = false }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let recorder = RecorderContainerView(for: KeyboardShortcuts.Name("recorder-focus-test"))
        let field = NSTextField()
        window.contentView?.addSubview(recorder)
        window.contentView?.addSubview(field)

        #expect(window.makeFirstResponder(recorder))
        #expect(KeyboardShortcuts.isPaused)

        #expect(window.makeFirstResponder(field))
        #expect(!KeyboardShortcuts.isPaused)
    }
}
