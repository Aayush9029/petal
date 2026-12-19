public enum AudioInputKind: String, Equatable, Sendable {
    case builtIn = "built_in"
    case bluetooth
    case usb
    case virtual
    case other
}
