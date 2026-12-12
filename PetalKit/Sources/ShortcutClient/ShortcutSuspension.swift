/// The pause belongs to the object, so it ends when the owner goes away, even if the owner never ends it.
@MainActor
public final class ShortcutSuspension {
    private var resume: (@MainActor () -> Void)?

    public init(resume: @escaping @MainActor () -> Void) {
        self.resume = resume
    }

    /// Safe to call more than once.
    public func end() {
        let resume = resume
        self.resume = nil
        resume?()
    }

    isolated deinit {
        end()
    }
}
