import CoreGraphics
import Shared
@testable import ShortcutClient
import Testing

struct ShortcutKeyStateTests {
    @Test(arguments: [0, 49, 127, 128, 200, 255] as [CGKeyCode])
    func `the key state reads a key of any code up to 255`(code: CGKeyCode) {
        #expect(KeyCode.down { $0 == code } == [KeyCode(rawValue: code)!])
    }
}
