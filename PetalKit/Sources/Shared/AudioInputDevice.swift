public struct AudioInputDevice: Identifiable, Hashable, Sendable {
    public static let systemDefaultID = "system-default"
    public static let systemDefault = Self(id: systemDefaultID, name: "Default")

    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}
