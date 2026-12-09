import AppKit
import KeyboardShortcuts
import Shared
import SwiftUI

public struct ShortcutRecorder: View {
    @Binding private var setting: ShortcutSetting
    private let action: ShortcutAction
    private let suspend: @MainActor () -> ShortcutSuspension?
    @State private var capture = ShortcutCapture()

    public init(
        setting: Binding<ShortcutSetting>,
        for action: ShortcutAction = .dictate,
        suspend: @escaping @MainActor () -> ShortcutSuspension?
    ) {
        _setting = setting
        self.action = action
        self.suspend = suspend
    }

    public var body: some View {
        let face = RecorderFace(trigger: action.acceptedTrigger(in: setting), phase: capture.phase) { $0.keyCaps }
        ZStack {
            CaptureResponder(capture: capture, isListening: capture.isListening)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)

            VStack(spacing: 4) {
                HStack {
                    Button(action: record) {
                        pill(face.content)
                    }
                    .buttonStyle(.plain)

                    // Each control is its own branch, so SwiftUI gives it its own identity: a press that begins on one cannot end on the next.
                    switch face.trailing {
                    case .cancel?: trailingButton(.cancel)
                    case .confirmed?: trailingButton(.confirmed)
                    case .clear?: trailingButton(.clear)
                    case nil: EmptyView()
                    }
                }

                if let hint = face.hint {
                    Text(hint.text)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize()
                        .transition(.opacity)
                }
            }
        }
        .animation(.spring(duration: 0.4), value: face)
        .onDisappear(perform: capture.cancel)
    }

    private func trailingButton(_ control: RecorderFace.Trailing) -> some View {
        Button {
            control.click(capture: capture, setting: $setting)
        } label: {
            Image(systemName: control.symbolName)
                .fontWeight(.bold)
                .imageScale(.large)
                .foregroundColor(.secondary)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(control.accessibilityLabel)
        .transition(.scale.combined(with: .opacity).combined(with: .offset(x: -30)))
    }

    private static let pillHeight: CGFloat = 26

    private func pill(_ content: RecorderFace.Content) -> some View {
        ZStack {
            switch content {
            case .record:
                Text("RECORD")
                    .commandStyle()
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            case .prompt:
                HStack {
                    BlinkingLight()
                    Text("PRESS A KEY OR COMBO")
                        .commandStyle()
                        .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.horizontal, 8)
                .transition(.move(edge: .leading).combined(with: .opacity))
            case let .keys(caps):
                HStack(spacing: 2) {
                    ForEach(Array(caps.enumerated()), id: \.offset) { _, cap in
                        ShortcutSymbol(symbol: cap)
                            .transition(.move(edge: .leading).combined(with: .opacity))
                    }
                }
                .transition(.offset(x: -30).combined(with: .opacity))
            }
        }
        .padding(.horizontal, content.hasKeys ? 2 : 8)
        .frame(height: Self.pillHeight)
        .visualEffect(.adaptive(.windowBackground))
        .clipShape(outline(of: content))
        .overlay(outline(of: content).stroke(.secondary, lineWidth: 0.5).opacity(0.3))
        .contentShape(outline(of: content))
    }

    private func outline(of content: RecorderFace.Content) -> RoundedRectangle {
        content.hasKeys ? RoundedRectangle(cornerRadius: 6, style: .continuous) : RoundedRectangle(cornerRadius: Self.pillHeight / 2, style: .circular)
    }

    private func record() {
        capture.begin(for: action, suspend: suspend) { setting = .on($0) }
    }
}

struct RecorderFace: Equatable {
    enum Content: Equatable {
        case record
        case prompt
        case keys([String])

        var hasKeys: Bool {
            if case .keys = self { true } else { false }
        }
    }

    enum Trailing: Equatable {
        case cancel
        case confirmed
        case clear

        var symbolName: String {
            switch self {
            case .cancel, .clear: "xmark.circle.fill"
            case .confirmed: "checkmark.circle.fill"
            }
        }

        var accessibilityLabel: String {
            switch self {
            case .cancel: "Cancel recording"
            case .confirmed: "Shortcut saved"
            case .clear: "Clear shortcut"
            }
        }

        @MainActor
        func click(capture: ShortcutCapture, setting: Binding<ShortcutSetting>) {
            switch self {
            case .cancel: capture.cancel()
            case .confirmed: break
            case .clear: setting.wrappedValue = .off
            }
        }
    }

    var content: Content
    var trailing: Trailing?
    var hint: ShortcutRecording.Refusal?

    init(trigger: ShortcutTrigger?, phase: ShortcutCapture.Phase, keyCaps: (ShortcutTrigger) -> [String]) {
        switch (phase, trigger) {
        case let (.listening(recording), _):
            trailing = .cancel
            switch recording.status {
            case let .listening(preview?, _):
                content = .keys(keyCaps(.chord(preview)))
            case let .listening(nil, refusal):
                content = .prompt
                hint = refusal
            case .recorded, .cancelled, .tabbedAway:
                content = .prompt
            }
        case let (.confirmed, trigger?):
            content = .keys(keyCaps(trigger))
            trailing = .confirmed
        case let (.idle, trigger?):
            content = .keys(keyCaps(trigger))
            trailing = .clear
        case (.idle, nil), (.confirmed, nil):
            content = .record
            trailing = nil
        }
    }
}

extension ShortcutRecording.Refusal {
    var text: String {
        switch self {
        case .needsModifier: "Add ⌃, ⌥, ⌘ or fn to this key."
        case .bothSides: "Use one side of that modifier."
        case .keyTaken: "macOS or another app uses that key."
        }
    }
}

private struct CaptureResponder: NSViewRepresentable {
    let capture: ShortcutCapture
    let isListening: Bool

    func makeNSView(context: Context) -> CaptureResponderView {
        CaptureResponderView(capture: capture)
    }

    func updateNSView(_ view: CaptureResponderView, context: Context) {
        if isListening, view.window?.firstResponder !== view {
            view.window?.makeFirstResponder(view)
        }
    }
}

final class CaptureResponderView: NSView {
    let capture: ShortcutCapture
    private var windowObservers: [any NSObjectProtocol] = []

    init(capture: ShortcutCapture) {
        self.capture = capture
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { capture.isListening }

    override func resignFirstResponder() -> Bool {
        capture.cancel()
        return true
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        capture.cancel()
        windowObservers.forEach(NotificationCenter.default.removeObserver)
        guard let newWindow else { return windowObservers = [] }
        windowObservers = [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: newWindow, queue: nil) { [capture] _ in
                MainActor.assumeIsolated { capture.cancel() }
            }
        }
    }

    isolated deinit {
        windowObservers.forEach(NotificationCenter.default.removeObserver)
    }
}
