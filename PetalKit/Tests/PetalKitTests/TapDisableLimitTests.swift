@testable import ShortcutClient
import Testing

struct TapDisableLimitTests {
    @Test
    func `three disables within ten seconds are allowed and a fourth is not`() {
        var limit = DisableLimit()

        #expect([100, 103, 106, 109.9].map { limit.allowsDisable(at: $0) } == [true, true, true, false])
    }

    @Test
    func `a fourth disable is allowed once the first is ten seconds old`() {
        var limit = DisableLimit()

        #expect([100, 103, 106, 110, 112].map { limit.allowsDisable(at: $0) } == [true, true, true, true, false])
    }
}
