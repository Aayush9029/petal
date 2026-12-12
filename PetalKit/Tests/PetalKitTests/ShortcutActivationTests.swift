import Foundation
import Shared
import Testing

struct ShortcutActivationTests {
    @Test(arguments: [
        (ShortcutActivation.holdOrToggle, 0.0, PushToTalkThreshold.long, true),
        (.holdOrToggle, 1.99, .long, true),
        (.holdOrToggle, 2.0, .long, false),
        (.holdOrToggle, 0.29, .brief, true),
        (.holdOrToggle, 0.3, .brief, false),
        (.holdOrToggle, 0.39, .short, true),
        (.holdOrToggle, 0.4, .short, false),
        (.holdOrToggle, 0.99, .medium, true),
        (.holdOrToggle, 1.0, .medium, false),
        (.hold, 0.0, .long, false),
        (.hold, 0.1, .brief, false),
        (.hold, 5.0, .long, false),
        (.toggle, 0.0, .brief, true),
        (.toggle, 0.5, .short, true),
        (.toggle, 30.0, .brief, true),
    ])
    func `a release keeps the recording running as the mode and the hold duration say`(
        activation: ShortcutActivation,
        hold: TimeInterval,
        holdDuration: PushToTalkThreshold,
        keepsRunning: Bool
    ) {
        #expect(activation.keepsRecordingRunning(afterHolding: hold, holdDuration: holdDuration) == keepsRunning)
    }
}
