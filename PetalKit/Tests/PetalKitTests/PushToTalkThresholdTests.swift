import Shared
import Testing

struct PushToTalkThresholdTests {
    @Test(arguments: [
        ("short", 0.4),
        ("medium", 1.0),
        ("long", 2.0),
        ("brief", 0.3),
    ])
    func `a stored hold duration reads as the same seconds`(raw: String, seconds: Double) {
        #expect(PushToTalkThreshold(rawValue: raw)?.seconds == seconds)
    }

    @Test
    func `the hold durations are listed from the shortest to the longest`() {
        let seconds = PushToTalkThreshold.allCases.map(\.seconds)
        #expect(seconds == seconds.sorted())
    }
}
