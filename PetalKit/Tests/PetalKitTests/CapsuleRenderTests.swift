import Foundation
import ImageIO
import SwiftUI
import Testing
@testable import UI

/// Run with `TEST_RUNNER_PETAL_CAPSULE_CAPTURE_DIR=<dir> xcodebuild test …`.
@MainActor
@Suite(.enabled(if: ProcessInfo.processInfo.environment["PETAL_CAPSULE_CAPTURE_DIR"] != nil))
struct CapsuleRenderTests {
    private typealias Curve = CapsuleChoreography

    private enum Backdrop: String, CaseIterable {
        case light
        case dark
        case busy
    }

    private struct Shot {
        var name: String
        var time: Double
        var phase: FloatingCapsuleState.Phase
        var interaction: CapsuleRecordingInteraction = .idle
    }

    private static func timeline(at time: Double) -> CapsuleTimeline {
        let events: [(Double, (inout CapsuleTimeline, Double) -> Void)] = [
            (0, { $0.present(size: CapsuleTimeline.defaultSize, glow: FloatingCapsuleState.Phase.recording.capsuleGlow, at: $1) }),
            (2, { $0.setSplit(true, at: $1) }),
            (2.5, { $0.setHover(stop: false, transcribe: true, at: $1) }),
            (2.8, { $0.setHover(stop: true, transcribe: false, at: $1) }),
            (3.3, { $0.setHover(stop: false, transcribe: false, at: $1) }),
            (3.5, { $0.setSplit(false, at: $1) }),
            (4, { $0.pulse(at: $1); $0.setGlow(FloatingCapsuleState.Phase.transcribing.capsuleGlow, at: $1) }),
            (6, { $0.pulse(at: $1); $0.setGlow(FloatingCapsuleState.Phase.copiedToClipboard.capsuleGlow, at: $1) }),
            (8, { $0.dismiss(at: $1) }),
        ]
        var timeline = CapsuleTimeline()
        for (eventTime, apply) in events where eventTime <= time {
            apply(&timeline, eventTime)
        }
        return timeline
    }

    private static let shots: [Shot] = [
        Shot(name: "01-drop", time: 0.08, phase: .recording),
        Shot(name: "02-grow", time: 0.16, phase: .recording),
        Shot(name: "03-ripple", time: 0.30, phase: .recording),
        Shot(name: "04-rise", time: 0.60, phase: .recording),
        Shot(name: "05-recording", time: 1.80, phase: .recording),
        Shot(name: "06-split-neck", time: 2.10, phase: .recording, interaction: .hovered),
        Shot(name: "07-split", time: 2.20, phase: .recording, interaction: .hovered),
        Shot(name: "08a-transcribe-hover", time: 2.75, phase: .recording, interaction: .hovered),
        Shot(name: "08b-stop-hover", time: 3.20, phase: .recording, interaction: .hovered),
        Shot(name: "08c-hover-out", time: 3.45, phase: .recording, interaction: .hovered),
        Shot(name: "09-merge", time: 3.62, phase: .recording),
        Shot(name: "10-pulse", time: 4.10, phase: .transcribing),
        Shot(name: "11-pulse-ripple", time: 4.35, phase: .transcribing),
        Shot(name: "12-transcribing", time: 5.50, phase: .transcribing),
        Shot(name: "13-copied", time: 7.00, phase: .copiedToClipboard),
        Shot(name: "14-dismiss", time: 8.08, phase: .copiedToClipboard),
        Shot(name: "15-dismiss-shrink", time: 8.18, phase: .copiedToClipboard),
        Shot(name: "16-dismiss-lift", time: 8.32, phase: .copiedToClipboard),
    ]

    @Test func renderFrames() throws {
        let directory = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["PETAL_CAPSULE_CAPTURE_DIR"]))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let state = FloatingCapsuleState()
        state.level = 0.6

        var materials: [(String, CapsuleStage.Material)] = [("future", .future)]
        if #available(macOS 26.0, *) {
            materials.append(("glass", .systemGlass))
        }
        for (materialName, material) in materials {
        for backdrop in Backdrop.allCases {
            for shot in Self.shots {
                state.phase = shot.phase
                let scheme: ColorScheme = material == .future || backdrop != .light ? .dark : .light
                let scene = CapsuleScene(frame: Self.timeline(at: shot.time).frame(at: shot.time), material: material) {
                    Group {
                        if shot.phase == .recording {
                            CapsuleRecordingPill(level: 0.6, bars: WaveformMetrics.capsuleBars, interaction: shot.interaction) {}
                        } else {
                            FloatingCapsulePhaseContent(state: state, phase: shot.phase, blur: 0)
                        }
                    }
                    .fixedSize()
                    .environment(\.capsuleStageDrawsGlass, true)
                    .environment(\.colorScheme, scheme)
                } secondary: {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(.red)
                        .frame(width: Curve.secondarySize.width, height: Curve.secondarySize.height)
                }
                let view = scene
                    .background { background(backdrop) }
                    .environment(\.colorScheme, backdrop == .light ? .light : .dark)
                try write(view, to: directory.appendingPathComponent("\(materialName)-\(backdrop.rawValue)-\(shot.name).png"))
            }
        }
        }
    }

    @Test func renderCausticShimmer() throws {
        let directory = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["PETAL_CAPSULE_CAPTURE_DIR"]))
            .appendingPathComponent("caustic")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let frame = Self.timeline(at: 1.9).frame(at: 1.9)
        for (time, level) in [(0.0, 0.0), (1.0, 0.0), (2.0, 0.0), (3.0, 0.0), (4.0, 0.0), (2.0, 0.9)] {
            let scene = CapsuleScene(frame: frame, light: CapsuleLight(time: time, level: level, strength: 0.5)) {
                CapsuleRecordingPill(level: 0.6, bars: WaveformMetrics.capsuleBars, interaction: .idle) {}
                    .fixedSize()
                    .environment(\.colorScheme, .dark)
            } secondary: {
                EmptyView()
            }
            try write(
                scene.background { background(.dark) },
                to: directory.appendingPathComponent("caustic-t\(time)-level\(level).png")
            )
        }
    }

    @Test func renderSpinConfirmAndBurst() throws {
        let directory = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["PETAL_CAPSULE_CAPTURE_DIR"]))
            .appendingPathComponent("states")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let state = FloatingCapsuleState()
        state.phase = .transcribing

        var spin = CapsuleTimeline()
        spin.present(size: CapsuleTimeline.defaultSize, glow: FloatingCapsuleState.Phase.transcribing.capsuleGlow, at: 0)
        spin.setOrbit(true, at: 0)
        var confirm = CapsuleTimeline()
        confirm.present(size: CapsuleTimeline.defaultSize, glow: FloatingCapsuleState.Phase.recording.capsuleGlow, at: 0)
        confirm.setSplit(true, at: 1)
        confirm.setDanger(true, at: 2)
        confirm.setGlow([0.36, 0.06, 0.08], at: 2)
        var burst = confirm
        burst.dismiss(at: 3, style: .burst)

        var shots: [(String, CapsuleTimeline, Double, Bool)] = []
        for time in [0.4, 0.8, 1.2, 1.6, 2.0, 2.4, 2.8, 3.2] {
            shots.append(("spin-\(time)", spin, time, false))
        }
        for time in [1.95, 2.10, 2.25, 2.6] {
            shots.append(("confirm-\(time)", confirm, time, true))
        }
        for time in [3.0, 3.04, 3.08, 3.14, 3.22, 3.32, 3.42, 3.5] {
            shots.append(("burst-\(time)", burst, time, true))
        }

        var materials: [(String, CapsuleStage.Material)] = [("future", .future)]
        if #available(macOS 26.0, *) {
            materials.append(("glass", .systemGlass))
        }
        for (materialName, material) in materials {
            for backdrop in [Backdrop.light, .dark] {
                let strength = material == .systemGlass ? 0.2 : (backdrop == .dark ? 0.5 : 0.7)
                for (name, timeline, time, recording) in shots {
                    let orbit = timeline.orbit(at: time)
                    let light = CapsuleLight(
                        time: time,
                        strength: strength,
                        orbitTurns: orbit.turns,
                        orbitStrength: orbit.strength
                    )
                    let scheme: ColorScheme = material == .future || backdrop == .dark ? .dark : .light
                    let scene = CapsuleScene(frame: timeline.frame(at: time), material: material, light: light) {
                        Group {
                            if recording {
                                CapsuleRecordingPill(level: 0.6, bars: WaveformMetrics.capsuleBars, interaction: .confirmingCancel) {}
                            } else {
                                FloatingCapsulePhaseContent(state: state, phase: .transcribing, blur: 0)
                            }
                        }
                        .fixedSize()
                        .environment(\.capsuleStageDrawsGlass, true)
                        .environment(\.colorScheme, scheme)
                    } secondary: {
                        Image(systemName: "trash.fill")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(.red)
                            .frame(width: Curve.secondarySize.width, height: Curve.secondarySize.height)
                    }
                    try write(
                        scene.background { background(backdrop) }.environment(\.colorScheme, scheme),
                        to: directory.appendingPathComponent("\(materialName)-\(backdrop.rawValue)-\(name).png")
                    )
                }
            }
        }
    }

    private struct TranscriptShot {
        var name: String
        var timeline: CapsuleTimeline
        var time: Double
        var phase = FloatingCapsuleState.Phase.recording
        var interaction = CapsuleRecordingInteraction.idle
        var toneTime = 0.0
        var orbitTurns: Double?
        var reduceMotion = false
    }

    private static let script = [
        "The quick brown fox jumps over the lazy dog",
        "and keeps running through the long grass until the sun goes down",
        "behind the hills while the evening turns cold and quiet",
    ]

    private static func window(_ sentences: Int) -> TranscriptWindow {
        var window = TranscriptWindow()
        window.update(script.prefix(sentences).joined(separator: " "), cutting: TranscriptWindow.typeset)
        return window
    }

    private static func transcriptShots() -> [TranscriptShot] {
        typealias Phase = FloatingCapsuleState.Phase
        func timeline(
            _ window: TranscriptWindow,
            _ events: (inout CapsuleTimeline) -> Void = { _ in }
        ) -> CapsuleTimeline {
            var timeline = CapsuleTimeline()
            timeline.present(size: CapsuleTimeline.defaultSize, glow: Phase.recording.capsuleGlow, at: 0)
            timeline.setWords(window, at: 2)
            events(&timeline)
            return timeline
        }
        func processing(_ phase: Phase) -> (inout CapsuleTimeline) -> Void {
            { timeline in
                timeline.pulse(at: 4)
                timeline.setGlow(phase.capsuleGlow, at: 4)
                timeline.setOrbit(true, at: 4)
            }
        }

        var oneLine = TranscriptWindow()
        oneLine.update("Testing one two", cutting: TranscriptWindow.typeset)
        let threeLines = window(2)
        let fourLines = window(3)
        let tall = timeline(threeLines)
        let split = timeline(threeLines) { $0.setSplit(true, at: 4) }
        let confirm = timeline(threeLines) {
            $0.setSplit(true, at: 4)
            $0.setDanger(true, at: 5)
            $0.setGlow([0.36, 0.06, 0.08], at: 5)
        }
        let transcribing = timeline(threeLines, processing(.transcribing))
        let refining = timeline(threeLines, processing(.refining))
        let copied = timeline(threeLines) {
            $0.setWords(TranscriptWindow(), at: 4)
            $0.pulse(at: 4)
            $0.setGlow(Phase.copiedToClipboard.capsuleGlow, at: 4)
        }
        let dismiss = timeline(threeLines) { $0.dismiss(at: 4) }
        var burst = confirm
        burst.dismiss(at: 6, style: .burst)

        var shots = [TranscriptShot(name: "t-01-one-line", timeline: timeline(oneLine), time: 4)]
        for time in [2.04, 2.10, 2.20] {
            shots.append(.init(name: "t-02-first-line-opening-\(time)", timeline: timeline(oneLine), time: time))
        }
        shots += [
            .init(name: "t-03-three-lines", timeline: tall, time: 4),
            .init(name: "t-04-line-scroll-before", timeline: tall, time: 4),
            .init(name: "t-04-line-scroll-after", timeline: timeline(fourLines), time: 4),
            .init(name: "t-05-split", timeline: split, time: 5.5, interaction: .hovered),
            .init(name: "t-06-confirm", timeline: confirm, time: 6, interaction: .confirmingCancel),
        ]
        for (place, turns) in [("right-wall", 0.959), ("top", 0.709), ("left-wall", 0.459), ("bottom", 0.209)] {
            shots.append(.init(
                name: "t-07-transcribing-\(place)",
                timeline: transcribing,
                time: 6,
                phase: .transcribing,
                orbitTurns: turns
            ))
        }
        for sweep in [0.1, 0.5, 0.9] {
            shots.append(.init(
                name: "t-08-refining-\(sweep)",
                timeline: refining,
                time: 6,
                phase: .refining,
                toneTime: sweep * CapsuleTranscriptView.Tone.sweepPeriod,
                orbitTurns: 0.3
            ))
        }
        shots.append(.init(
            name: "t-08-refining-still",
            timeline: refining,
            time: 6,
            phase: .refining,
            orbitTurns: 0,
            reduceMotion: true
        ))
        for time in [4.05, 4.12, 4.25] {
            shots.append(.init(
                name: "t-09-shrink-back-\(time)",
                timeline: copied,
                time: time,
                phase: .copiedToClipboard
            ))
        }
        for time in [4.0, 4.08, 4.18, 4.32] {
            shots.append(.init(name: "t-10-dismiss-\(time)", timeline: dismiss, time: time))
        }
        for time in [6.04, 6.08, 6.14, 6.22] {
            shots.append(.init(
                name: "t-11-burst-\(time)",
                timeline: burst,
                time: time,
                interaction: .confirmingCancel
            ))
        }
        shots.append(.init(
            name: "t-12-pulse-ripple",
            timeline: transcribing,
            time: 4.35,
            phase: .transcribing,
            orbitTurns: 0.1
        ))
        var hugged = TranscriptWindow()
        hugged.update("Testing one two three four five", cutting: TranscriptWindow.typeset)
        var joined = hugged
        joined.update("Testing one two three four five six", cutting: TranscriptWindow.typeset)
        let joining = timeline(hugged) { $0.setWords(joined, at: 4) }
        let wrapping = timeline(threeLines) { $0.setWords(fourLines, at: 4) }
        for time in [4.0, 4.05, 4.12, 4.25] {
            shots.append(.init(name: "t-13-word-joins-\(time)", timeline: joining, time: time))
            shots.append(.init(name: "t-14-wrap-\(time)", timeline: wrapping, time: time))
        }
        return shots
    }

    @Test func renderTranscript() throws {
        let directory = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["PETAL_CAPSULE_CAPTURE_DIR"]))
            .appendingPathComponent("transcript")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let state = FloatingCapsuleState()

        var materials: [(String, CapsuleStage.Material)] = [("future", .future)]
        if #available(macOS 26.0, *) {
            materials.append(("glass", .systemGlass))
        }
        for (materialName, material) in materials {
            for backdrop in [Backdrop.light, .dark] {
                let strength = material == .systemGlass ? 0.2 : (backdrop == .dark ? 0.5 : 0.7)
                let scheme: ColorScheme = material == .future || backdrop == .dark ? .dark : .light
                for shot in Self.transcriptShots() {
                    state.phase = shot.phase
                    let light = CapsuleLight(
                        time: shot.reduceMotion ? 0 : shot.time,
                        strength: strength,
                        orbitTurns: shot.orbitTurns ?? 0,
                        orbitStrength: shot.orbitTurns == nil ? 0 : 1,
                        orbitIsStill: shot.reduceMotion
                    )
                    let bars = WaveformMetrics.capsuleBars(forRowWidth: shot.timeline.targetWidth)
                    let scene = CapsuleScene(frame: shot.timeline.frame(at: shot.time), material: material, light: light) {
                        Group {
                            if shot.phase == .recording {
                                CapsuleRecordingPill(level: 0.6, bars: bars, interaction: shot.interaction) {}
                            } else {
                                FloatingCapsulePhaseContent(state: state, phase: shot.phase, blur: 0, bars: bars)
                            }
                        }
                        .fixedSize()
                        .environment(\.capsuleStageDrawsGlass, true)
                        .environment(\.colorScheme, scheme)
                    } transcript: { pose in
                        CapsuleTranscriptView(
                            pose: pose,
                            tone: .init(phase: shot.phase, time: shot.toneTime, reduceMotion: shot.reduceMotion)
                        )
                        .environment(\.colorScheme, scheme)
                    } secondary: {
                        Image(systemName: shot.interaction == .confirmingCancel ? "trash.fill" : "stop.fill")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(.red)
                            .frame(width: Curve.secondarySize.width, height: Curve.secondarySize.height)
                    }
                    try write(
                        scene.background { background(backdrop) }.environment(\.colorScheme, scheme),
                        to: directory.appendingPathComponent("\(materialName)-\(backdrop.rawValue)-\(shot.name).png")
                    )
                }
            }
        }
    }

    @ViewBuilder
    private func background(_ backdrop: Backdrop) -> some View {
        switch backdrop {
        case .light:
            ZStack(alignment: .topLeading) {
                Color(white: 0.96)
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(0 ..< 8, id: \.self) { index in
                        RoundedRectangle(cornerRadius: 3)
                            .fill(Color(white: 0.78))
                            .frame(width: CGFloat(180 + (index * 53) % 200), height: 7)
                    }
                }
                .padding(20)
            }
        case .dark:
            LinearGradient(
                colors: [Color(red: 0.13, green: 0.12, blue: 0.20), Color(red: 0.05, green: 0.05, blue: 0.09)],
                startPoint: .top,
                endPoint: .bottom
            )
        case .busy:
            LinearGradient(
                colors: [.orange, .pink, .blue, .teal],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }

    private func write(_ view: some View, to url: URL) throws {
        let renderer = ImageRenderer(content: view.frame(width: Curve.stageSize.width, height: Curve.stageSize.height))
        renderer.scale = 2
        let image = try #require(renderer.cgImage)
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
    }
}
