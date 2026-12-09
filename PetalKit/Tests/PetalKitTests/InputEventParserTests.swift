import AppKit
import Carbon.HIToolbox
import CoreGraphics
import IOKit.hidsystem
import Shared
@testable import ShortcutClient
import Testing

struct InputEventParserTests {
    private static let hardware: Int64 = 0
    private static let rightOption = ModifierKey.rightOption.systemFlags
    private static let f18 = KeyCode(rawValue: UInt16(kVK_F18))!
    private static let systemDefined = CGEventType(rawValue: 14)!

    @Test
    func `a key-down is a press of that key with the event's flags and time`() throws {
        let event = try key(kVK_F18, down: true, flags: Self.rightOption, nanoseconds: 2_500_000_000)

        #expect(InputEvent(type: .keyDown, event: event) == InputEvent(
            kind: .keyDown(Self.f18, isRepeat: false),
            flags: HeldModifiers(option: .right),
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

        #expect(InputEvent(type: .keyUp, event: event) == InputEvent(kind: .keyUp(Self.f18), flags: HeldModifiers(option: .right), time: 1))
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

        #expect(InputEvent(type: type, event: event) == InputEvent(kind: .mouseDown, flags: HeldModifiers(command: .left), time: 1))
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
    func `a scroll that the user makes is a click with the event's flags`() throws {
        let event = try scroll(flags: ModifierKey.leftControl.systemFlags)

        #expect(InputEvent(type: .scrollWheel, event: event) == InputEvent(kind: .mouseDown, flags: HeldModifiers(control: .left), time: 1))
    }

    @Test(arguments: [1, 2, 3] as [Int64])
    func `scrolling that goes on by momentum is nothing`(momentumPhase: Int64) throws {
        #expect(try InputEvent(type: .scrollWheel, event: scroll(momentumPhase: momentumPhase)) == nil)
    }

    @Test
    func `a scroll event that moves nothing, as when two fingers rest on a trackpad, is nothing`() throws {
        #expect(try InputEvent(type: .scrollWheel, event: scroll(by: 0)) == nil)
    }

    @Test(arguments: [(1, 0), (0, -1)] as [(Int32, Int32)])
    func `a scroll along either axis is a click`(vertical: Int32, horizontal: Int32) throws {
        #expect(try InputEvent(type: .scrollWheel, event: scroll(by: vertical, horizontal: horizontal))?.kind == .mouseDown)
    }

    @Test
    func `a media key that goes down is a press of a key that is not a trigger's, with the event's flags and time`() throws {
        let event = try mediaKey(state: NX_KEYDOWN, flags: ModifierKey.function.systemFlags)

        #expect(InputEvent(type: Self.systemDefined, event: event) == InputEvent(
            kind: .mediaKeyDown(isRepeat: false),
            flags: HeldModifiers(function: true),
            time: 1
        ))
    }

    @Test
    func `a media key that repeats is a repeat`() throws {
        let event = try mediaKey(state: NX_KEYDOWN, isRepeat: true)

        #expect(InputEvent(type: Self.systemDefined, event: event)?.kind == .mediaKeyDown(isRepeat: true))
    }

    @Test
    func `a media key that goes up is nothing`() throws {
        #expect(try InputEvent(type: Self.systemDefined, event: mediaKey(state: NX_KEYUP)) == nil)
    }

    @Test(arguments: [NX_SUBTYPE_AUX_MOUSE_BUTTONS, NX_SUBTYPE_POWER_KEY, NX_SUBTYPE_MENU, 0])
    func `a system-defined event that is not a media key is nothing`(subtype: Int32) throws {
        #expect(try InputEvent(type: Self.systemDefined, event: mediaKey(state: NX_KEYDOWN, subtype: subtype)) == nil)
    }

    @Test
    func `an event that this process posted is nothing`() throws {
        let own = Int64(getpid())

        #expect(try InputEvent(type: .keyDown, event: key(kVK_F18, down: true, source: own)) == nil)
        #expect(try InputEvent(type: .keyUp, event: key(kVK_F18, down: false, source: own)) == nil)
        #expect(try InputEvent(type: .flagsChanged, event: flagsChange(kVK_Function, flags: ModifierKey.function.systemFlags, source: own)) == nil)
        #expect(try InputEvent(type: .leftMouseDown, event: mouse(.leftMouseDown, .left, source: own)) == nil)
        #expect(try InputEvent(type: .scrollWheel, event: scroll(source: own)) == nil)
        #expect(try InputEvent(type: Self.systemDefined, event: mediaKey(state: NX_KEYDOWN, source: own)) == nil)
    }

    @Test
    func `an event that another process posted is parsed`() throws {
        let event = try key(kVK_F18, down: true, source: Int64(getpid()) + 1)

        #expect(InputEvent(type: .keyDown, event: event)?.kind == .keyDown(Self.f18, isRepeat: false))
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

    private func scroll(
        by vertical: Int32 = -3,
        horizontal: Int32 = 0,
        momentumPhase: Int64 = 0,
        flags: UInt64 = 0,
        source: Int64 = hardware
    ) throws -> CGEvent {
        let event = try #require(
            CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: vertical, wheel2: horizontal, wheel3: 0)
        )
        event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentumPhase)
        return stamp(event, flags: flags, nanoseconds: 1_000_000_000, source: source)
    }

    private func mediaKey(
        state: Int32,
        isRepeat: Bool = false,
        subtype: Int32 = NX_SUBTYPE_AUX_CONTROL_BUTTONS,
        flags: UInt64 = 0,
        source: Int64 = hardware
    ) throws -> CGEvent {
        let event = try #require(NSEvent.otherEvent(
            with: .systemDefined,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            subtype: Int16(subtype),
            data1: Int(NX_KEYTYPE_SOUND_UP) << 16 | Int(state) << 8 | (isRepeat ? 1 : 0),
            data2: -1
        )?.cgEvent)
        return stamp(event, flags: flags, nanoseconds: 1_000_000_000, source: source)
    }

    private func stamp(_ event: CGEvent, flags: UInt64, nanoseconds: CGEventTimestamp, source: Int64) -> CGEvent {
        event.flags = CGEventFlags(rawValue: flags)
        event.timestamp = nanoseconds
        event.setIntegerValueField(.eventSourceUnixProcessID, value: source)
        return event
    }
}
