import Carbon.HIToolbox
import CoreGraphics
import Shared
@testable import ShortcutClient
import Testing

struct InputEventParserTests {
    private static let hardware: Int64 = 0
    private static let rightOption = ModifierKey.rightOption.systemFlags
    private static let f18 = KeyCode(rawValue: UInt16(kVK_F18))!

    @Test
    func `a key-down is a press of that key with the event's flags and time`() throws {
        let event = try key(kVK_F18, down: true, flags: Self.rightOption, nanoseconds: 2_500_000_000)

        #expect(InputEvent(type: .keyDown, event: event) == InputEvent(
            kind: .keyDown(Self.f18, isRepeat: false),
            held: HeldModifiers(option: .right),
            time: 2.5
        ))
    }

    @Test
    func `an auto-repeat is a repeat of that key`() throws {
        let event = try key(kVK_F18, down: true)
        event.setIntegerValueField(.keyboardEventAutorepeat, value: 1)

        #expect(InputEvent(type: .keyDown, event: event)?.kind == .keyDown(Self.f18, isRepeat: true))
    }

    @Test
    func `a key-up is a release of that key`() throws {
        let event = try key(kVK_F18, down: false, flags: Self.rightOption)

        #expect(InputEvent(type: .keyUp, event: event) == InputEvent(kind: .keyUp(Self.f18), held: HeldModifiers(option: .right), time: 1))
    }

    @Test(arguments: [
        (kVK_Control, ModifierKey.leftControl),
        (kVK_RightControl, .rightControl),
        (kVK_Option, .leftOption),
        (kVK_RightOption, .rightOption),
        (kVK_Shift, .leftShift),
        (kVK_RightShift, .rightShift),
        (kVK_Command, .leftCommand),
        (kVK_RightCommand, .rightCommand),
        (kVK_Function, .function),
    ])
    func `a flags change of a modifier key is its press or its release`(keyCode: Int, modifier: ModifierKey) throws {
        let down = try flagsChange(keyCode, flags: modifier.systemFlags)
        let up = try flagsChange(keyCode, flags: 0)

        #expect(InputEvent(type: .flagsChanged, event: down) == InputEvent(modifier: modifier, rawFlags: modifier.systemFlags, time: 1))
        #expect(InputEvent(type: .flagsChanged, event: down)?.kind == .modifierDown(modifier))
        #expect(InputEvent(type: .flagsChanged, event: up)?.kind == .modifierUp(modifier))
    }

    @Test(arguments: [kVK_CapsLock, kVK_F18, kVK_ANSI_A, 0xB3])
    func `a flags change of a key that is not a modifier is nothing`(keyCode: Int) throws {
        let event = try flagsChange(keyCode, flags: CGEventFlags.maskAlphaShift.rawValue)

        #expect(InputEvent(type: .flagsChanged, event: event) == nil)
    }

    @Test(arguments: [kVK_CapsLock, kVK_Function, kVK_RightCommand])
    func `a key event with the key code of a modifier is nothing`(keyCode: Int) throws {
        #expect(try InputEvent(type: .keyDown, event: key(keyCode, down: true)) == nil)
        #expect(try InputEvent(type: .keyUp, event: key(keyCode, down: false)) == nil)
    }

    @Test(arguments: [
        (CGEventType.leftMouseDown, CGMouseButton.left),
        (.rightMouseDown, .right),
        (.otherMouseDown, .center),
    ])
    func `a mouse-down of any button is a click with the event's flags`(type: CGEventType, button: CGMouseButton) throws {
        let event = try mouse(type, button, flags: ModifierKey.leftCommand.systemFlags)

        #expect(InputEvent(type: type, event: event) == InputEvent(kind: .mouseDown, held: HeldModifiers(command: .left), time: 1))
    }

    @Test(arguments: [
        (CGEventType.leftMouseUp, CGMouseButton.left),
        (.otherMouseUp, .center),
        (.mouseMoved, .left),
        (.leftMouseDragged, .left),
    ])
    func `any other mouse event is nothing`(type: CGEventType, button: CGMouseButton) throws {
        #expect(try InputEvent(type: type, event: mouse(type, button)) == nil)
    }

    @Test
    func `an event that this process posted is nothing`() throws {
        let own = Int64(getpid())

        #expect(try InputEvent(type: .keyDown, event: key(kVK_F18, down: true, source: own)) == nil)
        #expect(try InputEvent(type: .keyUp, event: key(kVK_F18, down: false, source: own)) == nil)
        #expect(try InputEvent(type: .flagsChanged, event: flagsChange(kVK_Function, flags: ModifierKey.function.systemFlags, source: own)) == nil)
        #expect(try InputEvent(type: .leftMouseDown, event: mouse(.leftMouseDown, .left, source: own)) == nil)
    }

    @Test
    func `an event that another process posted is parsed`() throws {
        let event = try key(kVK_F18, down: true, source: Int64(getpid()) + 1)

        #expect(InputEvent(type: .keyDown, event: event)?.kind == .keyDown(Self.f18, isRepeat: false))
    }

    @Test
    func `an event with no timestamp gets the time now`() throws {
        let event = try key(kVK_F18, down: true, nanoseconds: 0)

        let before = InputEvent.now
        let time = try #require(InputEvent(type: .keyDown, event: event)).time
        #expect(before <= time)
        #expect(time <= InputEvent.now)
    }

    private func key(
        _ keyCode: Int,
        down: Bool,
        flags: UInt64 = 0,
        nanoseconds: CGEventTimestamp = 1_000_000_000,
        source: Int64 = hardware
    ) throws -> CGEvent {
        let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(keyCode), keyDown: down))
        return stamp(event, flags: flags, nanoseconds: nanoseconds, source: source)
    }

    private func flagsChange(_ keyCode: Int, flags: UInt64, source: Int64 = hardware) throws -> CGEvent {
        let event = try #require(CGEvent(source: nil))
        event.type = .flagsChanged
        event.setIntegerValueField(.keyboardEventKeycode, value: Int64(keyCode))
        return stamp(event, flags: flags, nanoseconds: 1_000_000_000, source: source)
    }

    private func mouse(_ type: CGEventType, _ button: CGMouseButton, flags: UInt64 = 0, source: Int64 = hardware) throws -> CGEvent {
        let event = try #require(CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: .zero, mouseButton: button))
        return stamp(event, flags: flags, nanoseconds: 1_000_000_000, source: source)
    }

    private func stamp(_ event: CGEvent, flags: UInt64, nanoseconds: CGEventTimestamp, source: Int64) -> CGEvent {
        event.flags = CGEventFlags(rawValue: flags)
        event.timestamp = nanoseconds
        event.setIntegerValueField(.eventSourceUnixProcessID, value: source)
        return event
    }
}
