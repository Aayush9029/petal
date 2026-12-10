@testable import ShortcutClient
import Testing

struct TapDisableLimitTests {
    @Test
    func `three disables within ten seconds are allowed and a fourth is not`() {
        let limit = DisableLimit()

        #expect([100, 103, 106, 109.9].map { limit.allowsDisable(at: $0) } == [true, true, true, false])
    }

    @Test
    func `a fourth disable is allowed once the first is ten seconds old`() {
        let limit = DisableLimit()

        #expect([100, 103, 106, 110, 112].map { limit.allowsDisable(at: $0) } == [true, true, true, true, false])
    }

    @Test
    func `a tap is allowed until a disable is refused, and again sixty seconds after that`() {
        let limit = DisableLimit()
        #expect(limit.allowsTap(at: 100))

        _ = [100, 103, 106].map { limit.allowsDisable(at: $0) }
        #expect(limit.allowsTap(at: 107))

        _ = limit.allowsDisable(at: 109)
        #expect([109, 140, 168.9, 169, 500].map { limit.allowsTap(at: $0) } == [false, false, false, true, true])
    }
}
