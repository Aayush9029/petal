import AppKit
import SwiftUI

/// Cuts a window off that resizes itself from inside its own resize. Without it the main thread recurses until the stack overflows.
@MainActor
enum ResizeLoopGuard {
    private static let deepestResize = 12
    private static var depth = 0
    private static var reported: Set<ObjectIdentifier> = []

    static func install(report: @escaping @MainActor (String) -> Void) {
        let selector = #selector(NSWindow.setFrame(_:display:))
        guard let method = class_getInstanceMethod(NSWindow.self, selector) else { return }
        typealias SetFrame = @convention(c) (NSWindow, Selector, NSRect, Bool) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: SetFrame.self)
        let replacement: @convention(block) (NSWindow, NSRect, Bool) -> Void = { window, frame, display in
            MainActor.assumeIsolated {
                guard depth < deepestResize else {
                    stop(window, wanted: frame, report: report)
                    return
                }
                depth += 1
                defer { depth -= 1 }
                original(window, selector, frame, display)
            }
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
    }

    private static func stop(_ window: NSWindow, wanted: NSRect, report: (String) -> Void) {
        guard reported.insert(ObjectIdentifier(window)).inserted else { return }
        let content = window.contentView
        (content as? any SizingWindow)?.sizingOptions = []
        report(
            "Stopped a resize loop in \(type(of: window)) \"\(window.title)\", id \(window.identifier?.rawValue ?? "none"), visible \(window.isVisible), frame \(window.frame), wanted \(wanted), limits \(window.contentMinSize) to \(window.contentMaxSize), content \(content.map { String(describing: type(of: $0)).prefix(120) } ?? "none"), fitting \(content?.fittingSize ?? .zero)"
        )
    }
}

@MainActor
private protocol SizingWindow: AnyObject {
    var sizingOptions: NSHostingSizingOptions { get set }
}

extension NSHostingView: SizingWindow {}
