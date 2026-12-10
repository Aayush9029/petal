import Testing
@testable import KeyboardShortcuts

struct ShortcutRecorderTests {
    typealias Mode = UnifiedShortcutRecorder.Mode

    let fn = RecordedShortcut.singleKey(keyCode: 63, isModifier: true, displayName: "fn")

    @Test
    func `a click on the checkmark shown right after a recording keeps the shortcut`() {
        let justRecorded = Mode.set(["fn"], justRecorded: true)

        let clicked = justRecorded.clickingTrailingControl(shortcut: fn)

        #expect(justRecorded.trailingControl?.symbolName == "checkmark.circle.fill")
        #expect(clicked.shortcut == fn)
        #expect(clicked.mode == justRecorded)
    }

    @Test
    func `a click on the x clears a recorded shortcut once the confirmation has passed`() {
        let recorded = Mode.set(["fn"])

        let clicked = recorded.clickingTrailingControl(shortcut: fn)

        #expect(recorded.trailingControl?.symbolName == "xmark.circle.fill")
        #expect(clicked.shortcut == .unconfigured)
        #expect(clicked.mode == .ready)
    }

    @Test
    func `a click on the x while recording cancels and keeps the shortcut`() {
        let clicked = Mode.recording.clickingTrailingControl(shortcut: fn)

        #expect(Mode.recording.trailingControl?.symbolName == "xmark.circle.fill")
        #expect(clicked.shortcut == fn)
        #expect(clicked.mode == .set(["fn"]))
    }

    @Test
    func `an empty recorder has no trailing control`() {
        #expect(Mode.ready.trailingControl == nil)
    }
}
