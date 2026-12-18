@MainActor
public final class ShortcutSuspension {
    private var resume: (@MainActor () -> Void)?

    public init(resume: @escaping @MainActor () -> Void) {
        self.resume = resume
    }

    public func end() {
        let resume = resume
        self.resume = nil
        resume?()
    }

    isolated deinit {
        end()
    }
}
