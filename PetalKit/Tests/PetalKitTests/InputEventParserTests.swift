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
    func `key events preserve key code, repeat flag, modifiers, and timestamp while ignoring modifier key codes`() throws {
        let down = try key(kVK_F18, down: true, flags: Self.rightOption, nanoseconds: 2_500_000_000)
        #expect(InputEvent(type: .keyDown, event: down) == InputEvent(
            kind: .keyDown(Self.f18, isRepeat: false),
            flags: HeldModifiers(option: .right),
            time: 2.5
        ))

        let repeated = try key(kVK_F18, down: true)
        repeated.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        #expect(InputEvent(type: .keyDown, event: repeated)?.kind == .keyDown(Self.f18, isRepeat: true))

        let up = try key(kVK_F18, down: false, flags: Self.rightOption)
        #expect(InputEvent(type: .keyUp, event: up) == InputEvent(kind: .keyUp(Self.f18), flags: HeldModifiers(option: .right), time: 1))

        for code in [kVK_CapsLock, kVK_Function, kVK_RightCommand] {
            #expect(try InputEvent(type: .keyDown, event: key(code, down: true)) == nil)
            #expect(try InputEvent(type: .keyUp, event: key(code, down: false)) == nil)
        }
    }

    @Test
    func `flagsChanged parses all nine modifier keys and ignores Caps Lock and ordinary keys`() throws {
        let modifiers: [(Int, ModifierKey)] = [
            (kVK_Control, .leftControl), (kVK_RightControl, .rightControl),
            (kVK_Option, .leftOption), (kVK_RightOption, .rightOption),
            (kVK_Shift, .leftShift), (kVK_RightShift, .rightShift),
            (kVK_Command, .leftCommand), (kVK_RightCommand, .rightCommand),
            (kVK_Function, .function),
        ]
        for (keyCode, modifier) in modifiers {
            let down = try flagsChange(keyCode, flags: modifier.systemFlags)
            let up = try flagsChange(keyCode, flags: 0)
            #expect(InputEvent(type: .flagsChanged, event: down) == InputEvent(modifier: modifier, rawFlags: modifier.systemFlags, time: 1))
            #expect(InputEvent(type: .flagsChanged, event: down)?.kind == .modifierDown(modifier))
            #expect(InputEvent(type: .flagsChanged, event: up)?.kind == .modifierUp(modifier))
        }

        for nonModifier in [kVK_CapsLock, kVK_F18, kVK_ANSI_A, 0xB3] {
            #expect(try InputEvent(type: .flagsChanged, event: flagsChange(nonModifier, flags: CGEventFlags.maskAlphaShift.rawValue)) == nil)
        }
    }

    @Test
    func `mouse down and active scroll count as clicks while mouse up, momentum scroll, and zero-delta scroll are ignored`() throws {
        for (type, button) in [
            (CGEventType.leftMouseDown, CGMouseButton.left),
            (.rightMouseDown, .right),
            (.otherMouseDown, .center),
        ] {
            let event = try mouse(type, button, flags: ModifierKey.leftCommand.systemFlags)
            #expect(InputEvent(type: type, event: event) == InputEvent(kind: .mouseDown, flags: HeldModifiers(command: .left), time: 1))
        }

        for (type, button) in [
            (CGEventType.leftMouseUp, CGMouseButton.left),
            (.otherMouseUp, .center),
            (.mouseMoved, .left),
            (.leftMouseDragged, .left),
        ] {
            #expect(try InputEvent(type: type, event: mouse(type, button)) == nil)
        }

        let verticalScroll = try scroll(flags: ModifierKey.leftControl.systemFlags)
        #expect(InputEvent(type: .scrollWheel, event: verticalScroll) == InputEvent(kind: .mouseDown, flags: HeldModifiers(control: .left), time: 1))
        #expect(try InputEvent(type: .scrollWheel, event: scroll(by: 0, horizontal: -1))?.kind == .mouseDown)

        for momentumPhase in [1, 2, 3] as [Int64] {
            #expect(try InputEvent(type: .scrollWheel, event: scroll(momentumPhase: momentumPhase)) == nil)
        }
        #expect(try InputEvent(type: .scrollWheel, event: scroll(by: 0)) == nil)
    }

    @Test
    func `media key-down and repeat parse while key-up and non-media system events are ignored`() throws {
        let down = try mediaKey(state: NX_KEYDOWN, flags: ModifierKey.function.systemFlags)
        #expect(InputEvent(type: Self.systemDefined, event: down) == InputEvent(
            kind: .mediaKeyDown(isRepeat: false),
            flags: HeldModifiers(function: true),
            time: 1
        ))
        #expect(try InputEvent(type: Self.systemDefined, event: mediaKey(state: NX_KEYDOWN, isRepeat: true))?.kind == .mediaKeyDown(isRepeat: true))
        #expect(try InputEvent(type: Self.systemDefined, event: mediaKey(state: NX_KEYUP)) == nil)

        for subtype in [NX_SUBTYPE_AUX_MOUSE_BUTTONS, NX_SUBTYPE_POWER_KEY, NX_SUBTYPE_MENU, 0] {
            #expect(try InputEvent(type: Self.systemDefined, event: mediaKey(state: NX_KEYDOWN, subtype: subtype)) == nil)
        }
    }

    @Test
    func `events posted by this process are ignored while events from other processes are parsed`() throws {
        let own = Int64(getpid())
        #expect(try InputEvent(type: .keyDown, event: key(kVK_F18, down: true, source: own)) == nil)
        #expect(try InputEvent(type: .keyUp, event: key(kVK_F18, down: false, source: own)) == nil)
        #expect(try InputEvent(type: .flagsChanged, event: flagsChange(kVK_Function, flags: ModifierKey.function.systemFlags, source: own)) == nil)
        #expect(try InputEvent(type: .leftMouseDown, event: mouse(.leftMouseDown, .left, source: own)) == nil)
        #expect(try InputEvent(type: .scrollWheel, event: scroll(source: own)) == nil)
        #expect(try InputEvent(type: Self.systemDefined, event: mediaKey(state: NX_KEYDOWN, source: own)) == nil)

        let other = try key(kVK_F18, down: true, source: own + 1)
        #expect(InputEvent(type: .keyDown, event: other)?.kind == .keyDown(Self.f18, isRepeat: false))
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
