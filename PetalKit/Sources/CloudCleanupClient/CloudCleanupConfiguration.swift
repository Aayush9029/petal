import Shared

public struct CloudCleanupConfiguration: Equatable, Sendable {
    public var connection: CloudConnection
    public var model: CloudModel.ID
    public var systemPrompt: String
    public var tools: Set<CloudTool>
    /// The app that the words are for. Without it, the prompt names the frontmost app.
    public var appName: String?

    public init(connection: CloudConnection, model: CloudModel.ID, systemPrompt: String, tools: Set<CloudTool> = []) {
        self.connection = connection
        self.model = model
        self.systemPrompt = systemPrompt
        self.tools = tools
    }
}
