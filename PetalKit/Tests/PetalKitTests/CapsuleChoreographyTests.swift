import CoreGraphics
import Shared
import SwiftUI
import Testing
@testable import UI

@Suite struct CapsuleChoreographyTests {
    private typealias Curve = CapsuleChoreography
    private let size = CGSize(width: 198, height: 50)
    private let tallest = TranscriptWindow.Metrics.maxFootprint
    private let threeLines = TranscriptFixture.tallest

    private func presented(at time: Double = 0) -> CapsuleTimeline {
        var timeline = CapsuleTimeline()
        timeline.present(size: size, glow: [0.3, 0.12, 0.19], at: time)
        return timeline
    }

    @Test func hiddenUntilPresented() {
        let timeline = CapsuleTimeline()
        #expect(!timeline.frame(at: 10).isVisible)
        #expect(!presented(at: 1).frame(at: 0.5).isVisible)
    }

    @Test func dropGrowsIntoPill() {
        let timeline = presented()
        let early = timeline.frame(at: 0.1)
        #expect(early.pill.size.width < size.width * 0.5)
        #expect(early.pill.size.height <= early.pill.size.width)
        let settled = timeline.frame(at: 1.0)
        #expect(abs(settled.pill.size.width - size.width) < 1)
        #expect(settled.pill.size.height == size.height)
    }

    @Test func dropRisesToRest() {
        let timeline = presented()
        let start = timeline.frame(at: 0.05).pill.center.y
        let mid = timeline.frame(at: 0.5).pill.center.y
        let late = timeline.frame(at: 3).pill.center.y
        #expect(start > mid)
        #expect(mid > late)
        #expect(abs(late - Curve.restCenter.y) < 0.5)
    }

    @Test func appearSendsRipple() throws {
        let timeline = presented()
        let ripple = try #require(timeline.frame(at: 0.5).ripple)
        #expect(ripple.age > 0 && ripple.age < 0.5)
        #expect(ripple.strength == 1)
    }

    @Test func labelFadesInWithBlur() {
        let timeline = presented()
        #expect(timeline.frame(at: 0.05).contentOpacity == 0)
        #expect(timeline.frame(at: 0.05).contentBlur > 6)
        #expect(timeline.frame(at: 0.5).contentOpacity == 1)
        #expect(timeline.frame(at: 0.5).contentBlur == 0)
    }

    @Test func secondarySplitsOffAndPairStaysCentered() {
        var timeline = presented()
        #expect(timeline.frame(at: 1.9).secondary.size == .zero)
        timeline.setSplit(true, at: 2)
        let tucked = timeline.frame(at: 2)
        #expect(tucked.secondaryOpacity == 0)
        #expect(tucked.secondary.rect.maxX <= tucked.pill.rect.maxX + 0.5)

        let settled = timeline.frame(at: 3)
        #expect(settled.isSplit)
        #expect(settled.secondaryOpacity == 1)
        let gap = settled.secondary.rect.minX - settled.pill.rect.maxX
        #expect(gap > 0)
        let center = (settled.pill.rect.minX + settled.secondary.rect.maxX) / 2
        #expect(abs(center - Curve.restCenter.x) < 0.5)
    }

    @Test func secondaryMergesBackWhenUnsplit() {
        var timeline = presented()
        timeline.setSplit(true, at: 2)
        timeline.setSplit(false, at: 3)
        let frame = timeline.frame(at: 4)
        #expect(!frame.isSplit)
        #expect(frame.secondary.size == .zero)
        #expect(abs(frame.pill.center.x - Curve.restCenter.x) < 0.5)
    }

    @Test func orbitEasesInLoopsWithoutASeamAndEasesOut() {
        var timeline = presented()
        #expect(timeline.orbit(at: 1).strength == 0)
        timeline.setOrbit(true, at: 1)
        #expect(timeline.isOrbiting)
        var previous = timeline.orbit(at: 1)
        var previousStep = 0.0
        var time = 1.0
        while time < 6 {
            time += 1.0 / 120
            let orbit = timeline.orbit(at: time)
            #expect(orbit.turns >= 0 && orbit.turns < 1)
            var step = orbit.turns - previous.turns
            if step < -0.5 { step += 1 }
            #expect(step >= -1e-9)
            #expect(step <= Curve.orbitTurnsPerSecond / 120 + 1e-9)
            #expect(abs(step - previousStep) < 0.0015)
            previous = orbit
            previousStep = step
        }
        #expect(abs(previousStep - Curve.orbitTurnsPerSecond / 120) < 1e-6)
        #expect(timeline.orbit(at: 3).strength == 1)

        timeline.setOrbit(false, at: 6)
        #expect(!timeline.isOrbiting)
        let coasting = timeline.orbit(at: 6.2)
        #expect(coasting.strength > 0 && coasting.strength < 1)
        let rest = timeline.orbit(at: 6 + Curve.orbitRamp)
        #expect(rest.strength == 0)
        #expect(abs(timeline.orbit(at: 9).turns - rest.turns) < 1e-9)
    }

    @Test func deleteConfirmTurnsRedAndBack() {
        var timeline = presented()
        timeline.setDanger(true, at: 1)
        let mid = timeline.frame(at: 1.1).danger
        #expect(mid > 0 && mid < 1)
        #expect(timeline.frame(at: 2).danger > 0.99)
        timeline.setDanger(false, at: 2)
        #expect(timeline.frame(at: 3.5).danger < 0.01)
    }

    @Test func discardBurstsInsteadOfShrinking() throws {
        var timeline = presented()
        timeline.setSplit(true, at: 1)
        timeline.dismiss(at: 3, style: .burst)
        let start = timeline.frame(at: 3)
        let pop = timeline.frame(at: 3.12)
        #expect(pop.pill.size.width > start.pill.size.width)
        #expect(pop.visibility < 0.5)
        #expect(pop.contentOpacity == 0)
        #expect(try #require(pop.burstAge) > 0.09)
        #expect(try #require(pop.ripple).strength == 1)
        #expect(!timeline.frame(at: 3.001 + Curve.burstDuration).isVisible)

        var finished = presented()
        finished.dismiss(at: 3)
        #expect(finished.frame(at: 3.1).burstAge == nil)

        var reduced = presented()
        reduced.reduceMotion = true
        reduced.dismiss(at: 3, style: .burst)
        #expect(reduced.frame(at: 3.05).burstAge == nil)
    }

    @Test func processingPhasesOrbit() {
        #expect(FloatingCapsuleState.Phase.transcribing.isProcessing)
        #expect(FloatingCapsuleState.Phase.refining.isProcessing)
        #expect(FloatingCapsuleState.Phase.trimming.isProcessing)
        #expect(!FloatingCapsuleState.Phase.recording.isProcessing)
        #expect(!FloatingCapsuleState.Phase.copiedToClipboard.isProcessing)
    }

    @Test func mergeEndsInsideThePillWithoutAJump() {
        var timeline = presented()
        timeline.setSplit(true, at: 2)
        timeline.setSplit(false, at: 3)
        var previous = timeline.frame(at: 3)
        var time = 3.0
        while time < 4 {
            time += 1.0 / 240
            let frame = timeline.frame(at: time)
            let step = abs(frame.secondary.size.width - previous.secondary.size.width)
                + abs(frame.secondary.center.x - previous.secondary.center.x)
            if frame.secondary.size == .zero {
                let bead = previous.secondary.rect
                let cap = previous.pill.rect.insetBy(dx: 10, dy: 10)
                #expect(previous.secondary.size == .zero || cap.contains(bead))
            } else {
                #expect(step < 4)
            }
            previous = frame
        }
        #expect(previous.secondary.size == .zero)
    }

    @Test func hoverGlowsEaseInAndOut() {
        var timeline = presented()
        timeline.setSplit(true, at: 1)
        timeline.setHover(stop: true, transcribe: false, at: 2)
        let rising = timeline.frame(at: 2.05).stopHover
        #expect(rising > 0 && rising < 1)
        #expect(timeline.frame(at: 2.8).stopHover > 0.99)
        #expect(timeline.frame(at: 2.8).transcribeHover == 0)
        timeline.setHover(stop: false, transcribe: true, at: 3)
        let falling = timeline.frame(at: 3.05)
        #expect(falling.stopHover > 0 && falling.stopHover < 1)
        #expect(falling.transcribeHover > 0)
        #expect(!timeline.isSettled(at: 3.5))
        timeline.reduceMotion = true
        #expect(timeline.frame(at: 3.01).transcribeHover == 1)
    }

    @Test func pulseWobblesAndRipplesThenSettles() throws {
        var timeline = presented()
        timeline.pulse(at: 4)
        let wobble = timeline.frame(at: 4.1)
        #expect(wobble.pill.size.height < size.height)
        #expect(wobble.pill.size.width > size.width)
        let ripple = try #require(wobble.ripple)
        #expect(ripple.strength < 1)
        #expect(abs(ripple.age - 0.1) < 1e-9)
        let settled = timeline.frame(at: 6)
        #expect(abs(settled.pill.size.height - size.height) < 0.1)
    }

    @Test func resizeSpringsToNewSize() {
        var timeline = presented()
        timeline.resize(to: CGSize(width: 240, height: 50), at: 2)
        let mid = timeline.frame(at: 2.1).pill.size.width
        #expect(mid > size.width && mid < 240)
        #expect(abs(timeline.frame(at: 3).pill.size.width - 240) < 0.5)
    }

    @Test func resizeRightAfterPresentSnaps() {
        var timeline = presented()
        timeline.resize(to: CGSize(width: 240, height: 50), at: 0.03)
        #expect(abs(timeline.frame(at: 2).pill.size.width - 240) < 0.01)
    }

    @MainActor @Test func levelSentEveryFrameFollowsTheVoice() {
        let start = 800_000_000.0
        let motion = CapsuleMotion()
        #expect(motion.level.value(at: start) == 0)
        for frame in 0 ..< 120 {
            motion.level.retarget(frame.isMultiple(of: 2) ? 0.58 : 0.62, at: start + Double(frame) / 60)
        }
        #expect(abs(motion.level.value(at: start + 2) - 0.6) < 0.05)
        for frame in 120 ..< 240 {
            motion.level.retarget(frame.isMultiple(of: 2) ? 0 : 0.01, at: start + Double(frame) / 60)
        }
        #expect(abs(motion.level.value(at: start + 4)) < 0.05)
    }

    @Test func trackingSpringMovesLikeACapsuleSpringAfterOneStep() {
        for omega in [4.0, 9.0] {
            var spring = CapsuleSpring(0, omega: omega)
            spring.retarget(0, at: 0, snap: true)
            spring.retarget(0.6, at: 1)
            var tracking = CapsuleTrackingSpring(0, omega: omega)
            tracking.retarget(0.6, at: 1)
            for time in [0.5, 1, 1.1, 1.5, 2, 4] {
                #expect(abs(tracking.value(at: time) - spring.value(at: time)) < 1e-12)
            }
        }
    }

    @Test func trackingSpringKeepsItsSpeedWhenTheTargetTurnsBack() {
        var tracking = CapsuleTrackingSpring(0, omega: 4)
        tracking.retarget(1, at: 0)
        tracking.retarget(0, at: 0.25)
        let value = 1 - 2 * exp(-1.0)
        let velocity = 4 * exp(-1.0)
        let expected = (value + (velocity + 4 * value) * 0.25) * exp(-1.0)
        #expect(abs(tracking.value(at: 0.5) - expected) < 1e-12)
    }

    @Test func diffusionSoftensFormingPulsingAndLeaving() {
        var timeline = presented()
        #expect(timeline.frame(at: 0.05).diffusion > 0.8)
        #expect(timeline.frame(at: 1).diffusion == 0)
        timeline.pulse(at: 2)
        #expect(timeline.frame(at: 2.05).diffusion > 0.3)
        #expect(timeline.frame(at: 3).diffusion < 0.01)
        timeline.dismiss(at: 4)
        #expect(!timeline.frame(at: 3.9).isDismissing)
        #expect(timeline.frame(at: 4.3).isDismissing)
        #expect(timeline.frame(at: 4.3).diffusion == 1)
        timeline.reduceMotion = true
        #expect(timeline.frame(at: 4.05).diffusion == 0)
    }

    @Test(arguments: [
        ("future", FloatingCapsuleBackgroundStyle.future),
        ("liquid", .future),
        ("liquidGlass", .liquidGlass),
        ("solid", .liquidGlass),
    ])
    func savedStylesMigrate(rawValue: String, style: FloatingCapsuleBackgroundStyle) {
        #expect(FloatingCapsuleBackgroundStyle(rawValue: rawValue) == style)
    }

    @Test func stylesSaveTheirCurrentNames() {
        #expect(FloatingCapsuleBackgroundStyle.allCases.map(\.rawValue) == ["future", "liquidGlass"])
        #expect(FloatingCapsuleBackgroundStyle(rawValue: "unknown") == nil)
    }

    @Test func dismissMergesShrinksAndLifts() {
        var timeline = presented()
        timeline.setSplit(true, at: 1)
        timeline.dismiss(at: 3)
        let start = timeline.frame(at: 3)
        let mid = timeline.frame(at: 3.2)
        #expect(mid.secondary.center.x < start.secondary.center.x)
        #expect(mid.pill.size.width < start.pill.size.width * 0.6)
        #expect(mid.pill.center.y < start.pill.center.y)
        #expect(mid.contentOpacity < 0.1)
        #expect(!mid.isSplit)
        #expect(!timeline.frame(at: 3.001 + Curve.dismissDuration).isVisible)
        #expect(timeline.isSettled(at: 3 + Curve.dismissDuration))
    }

    @Test func eventsAfterDismissAreIgnored() {
        var timeline = presented()
        timeline.dismiss(at: 2)
        let dismissed = timeline
        timeline.setSplit(true, at: 2.1)
        timeline.pulse(at: 2.1)
        timeline.resize(to: CGSize(width: 300, height: 50), at: 2.1)
        #expect(timeline == dismissed)
    }

    @Test func presentAgainDuringDismissRestarts() {
        var timeline = presented()
        timeline.dismiss(at: 2)
        timeline.present(size: size, glow: .zero, at: 2.2)
        #expect(timeline.isPresented)
        #expect(timeline.frame(at: 3.5).isVisible)
    }

    @Test func settlesAfterMotionEnds() {
        var timeline = presented()
        #expect(!timeline.isSettled(at: 1))
        #expect(timeline.isSettled(at: Curve.settleDuration))
        timeline.setSplit(true, at: 5)
        #expect(!timeline.isSettled(at: 6))
        let settled = timeline.frame(at: timeline.settledTime)
        let later = timeline.frame(at: timeline.settledTime + 10)
        #expect(abs(settled.pill.center.y - later.pill.center.y) < 0.25)
        #expect(abs(settled.secondary.center.x - later.secondary.center.x) < 0.01)
    }

    @Test func reduceMotionFadesInPlace() {
        var timeline = presented()
        timeline.reduceMotion = true
        let early = timeline.frame(at: 0.05)
        #expect(early.pill.size == size)
        #expect(early.pill.center == Curve.restCenter)
        #expect(early.ripple == nil)
        #expect(early.visibility > 0 && early.visibility < 1)
        timeline.setSplit(true, at: 1)
        #expect(timeline.frame(at: 1).isSplit)
        timeline.dismiss(at: 2)
        #expect(timeline.frame(at: 2.05).pill.size == size)
        #expect(!timeline.frame(at: 2.001 + Curve.reducedMotionFade).isVisible)
    }

    @Test(arguments: [
        (FloatingCapsuleState.Phase.hidden, FloatingCapsuleState.Phase.recording, CapsuleCue.present),
        (.hidden, .error("x"), .present),
        (.recording, .hidden, .dismiss),
        (.copiedToClipboard, .hidden, .dismiss),
        (.hidden, .hidden, .none),
        (.recording, .recording, .none),
        (.recording, .confirmCancel, .resize),
        (.recording, .trimming, .pulse),
        (.recording, .transcribing, .pulse),
        (.trimming, .speeding, .resize),
        (.speeding, .transcribing, .resize),
        (.transcribing, .refining, .pulse),
        (.refining, .copiedToClipboard, .pulse),
        (.copiedToClipboard, .accessibilityPrompt, .resize),
        (.error("a"), .error("b"), .resize),
    ])
    func phaseTransitionsMapToCues(
        old: FloatingCapsuleState.Phase,
        new: FloatingCapsuleState.Phase,
        cue: CapsuleCue
    ) {
        #expect(CapsuleCue.transition(from: old, to: new) == cue)
    }

    @Test func firstPhaseSeenByANewStagePresents() {
        #expect(CapsuleCue.transition(from: .recording, to: .recording, isPresented: false) == .present)
        #expect(CapsuleCue.transition(from: .recording, to: .recording, isPresented: true) == .none)
        #expect(CapsuleCue.transition(from: .recording, to: .hidden, isPresented: false) == .none)
        #expect(CapsuleCue.transition(from: .recording, to: .transcribing, isPresented: true) == .pulse)
    }

    @Test func stagePanelKeepsCapsuleAtClassicHeight() {
        let stageBottom = FloatingCapsuleLayout.bottomOffset(style: .future) + Curve.bottomInset
        #expect(stageBottom == 40)
        #expect(!FloatingCapsuleLayout.usesWindowShadow(style: .future))
        #expect(FloatingCapsuleLayout.dismissDuration(style: .future, reduceMotion: false) >= Curve.dismissDuration)
        if #available(macOS 26.0, *) {
            #expect(FloatingCapsuleLayout.usesStage(style: .liquidGlass))
        }
        #expect(FloatingCapsuleLayout.panelSize(style: .future, showsLiveTranscript: true) == Curve.stageSize)
        #expect(Curve.restCenter.y - Curve.pillHeight / 2 - tallest.height == 56)
    }

    @Test func loftGrowsAboveARowThatDoesNotMove() {
        let plain = presented()
        var timeline = presented()
        timeline.setWords(threeLines, at: 2)
        var top = plain.frame(at: 2).pill.rect.minY
        for step in 0...240 {
            let time = 2 + Double(step) / 120
            let frame = timeline.frame(at: time)
            let row = plain.frame(at: time).pill
            #expect(frame.pill.center == row.center)
            #expect(frame.pill.size.height == row.size.height)
            #expect(abs(frame.outline.rect.maxY - row.rect.maxY) < 1e-9)
            #expect(abs(frame.loftBlob.rect.maxY - row.rect.minY) < 1e-9)
            #expect(abs(frame.loftBlob.rect.minY - frame.outline.rect.minY) < 1e-9)
            #expect(frame.loftBlob.size.width == frame.outline.size.width)
            #expect(frame.outline.rect.minY <= top)
            top = frame.outline.rect.minY
        }
        let settled = timeline.frame(at: 4)
        #expect(abs(settled.outline.rect.minY - (plain.frame(at: 4).pill.rect.minY - tallest.height)) < 0.01)
        #expect(abs(settled.outline.size.width - tallest.width) < 0.01)
    }

    @Test func zeroLoftChangesNothing() {
        let events: [(Double, (inout CapsuleTimeline, Double) -> Void)] = [
            (2, { $0.setSplit(true, at: $1) }),
            (2.5, { $0.setHover(stop: true, transcribe: false, at: $1) }),
            (3, { $0.setSplit(false, at: $1) }),
            (4, { $0.pulse(at: $1) }),
            (5, { $0.resize(to: CGSize(width: 240, height: 50), at: $1) }),
        ]
        for style in [CapsuleTimeline.DismissStyle.shrink, .burst] {
            var plain = presented()
            var timeline = presented()
            for (time, apply) in events {
                apply(&plain, time)
                apply(&timeline, time)
                timeline.setWords(TranscriptWindow(), at: time)
            }
            plain.dismiss(at: 6, style: style)
            timeline.dismiss(at: 6, style: style)
            #expect(timeline == plain)
            for step in 0...780 {
                let frame = timeline.frame(at: Double(step) / 120)
                #expect(frame.loft == 0)
                #expect(frame.outline == frame.pill)
                #expect(frame.ripple?.loft ?? 0 == 0)
            }
        }
    }

    @Test func rowWidensToTheLoftAndNarrowsBack() {
        func width(_ timeline: CapsuleTimeline, at time: Double) -> CGFloat {
            timeline.frame(at: time).pill.size.width
        }

        var loftFirst = presented()
        loftFirst.setWords(threeLines, at: 2)
        let mid = width(loftFirst, at: 2.1)
        #expect(mid > size.width && mid < tallest.width)
        #expect(abs(width(loftFirst, at: 4) - tallest.width) < 0.01)
        loftFirst.resize(to: CGSize(width: 240, height: 50), at: 4)
        #expect(abs(width(loftFirst, at: 6) - tallest.width) < 0.01)
        loftFirst.setWords(TranscriptWindow(), at: 6)
        #expect(abs(width(loftFirst, at: 8) - 240) < 0.01)

        var rowFirst = presented()
        rowFirst.resize(to: CGSize(width: 320, height: 50), at: 2)
        rowFirst.setWords(threeLines, at: 3)
        #expect(abs(width(rowFirst, at: 5) - 320) < 0.01)
        rowFirst.resize(to: size, at: 5)
        #expect(abs(width(rowFirst, at: 7) - tallest.width) < 0.01)

        var oneWord = presented()
        oneWord.setWords(TranscriptFixture.window("abcdef"), at: 2)
        #expect(abs(width(oneWord, at: 4) - size.width) < 0.01)
        #expect(abs(oneWord.frame(at: 4).loft - 30) < 0.01)
    }

    @Test func stopDropSplitsAtTheRowCentreUnderATallBody() {
        var timeline = presented()
        timeline.setWords(threeLines, at: 2)
        timeline.setSplit(true, at: 4)
        let frame = timeline.frame(at: 6)
        #expect(frame.isSplit)
        #expect(abs(frame.outline.size.height - (Curve.pillHeight + tallest.height)) < 0.01)
        #expect(abs(frame.secondary.center.y - (frame.outline.rect.maxY - Curve.pillHeight / 2)) < 0.01)
        #expect(abs(frame.secondary.size.height - Curve.secondarySize.height) < 0.01)
        #expect(abs(frame.secondary.rect.minX - frame.outline.rect.maxX - Curve.gap) < 0.01)
        let center = (frame.outline.rect.minX + frame.secondary.rect.maxX) / 2
        #expect(abs(center - Curve.restCenter.x) < 0.5)
    }

    @Test func ripplesStartFromTheBodyTheCapsuleIsHeadingTo() throws {
        var appear = CapsuleTimeline()
        appear.present(size: size, words: threeLines, glow: .zero, at: 0)
        let first = try #require(appear.frame(at: 0.3).ripple)
        #expect(first.loft == tallest.height)
        #expect(first.halfSize == CGSize(width: tallest.width / 2, height: size.height / 2))

        var pulse = presented()
        pulse.setWords(threeLines, at: 2)
        pulse.setWords(TranscriptWindow(), at: 5)
        pulse.pulse(at: 5)
        let leaving = pulse.frame(at: 5.05)
        #expect(leaving.loft > tallest.height / 2)
        #expect(try #require(leaving.ripple).loft == 0)
        #expect(try #require(leaving.ripple).halfSize.width == size.width / 2)

        var burst = presented()
        burst.setWords(threeLines, at: 2)
        burst.dismiss(at: 5, style: .burst)
        #expect(abs(try #require(burst.frame(at: 5.1).ripple).loft - tallest.height) < 0.01)
    }

    @Test func pulseSquashesTheWholeBody() {
        var timeline = presented()
        timeline.setWords(threeLines, at: 2)
        timeline.pulse(at: 5)
        let frame = timeline.frame(at: 5.1)
        #expect(frame.pill.size.height < size.height)
        #expect(abs(frame.loft / tallest.height - frame.pill.size.height / size.height) < 1e-6)
    }

    @Test func dismissalKeepsTheRowOnTodaysPath() {
        func dismissed(words: TranscriptWindow?, style: CapsuleTimeline.DismissStyle) -> CapsuleTimeline {
            var timeline = presented()
            if let words {
                timeline.setWords(words, at: 1)
            }
            timeline.setSplit(true, at: 2)
            timeline.dismiss(at: 4, style: style)
            return timeline
        }
        for style in [CapsuleTimeline.DismissStyle.shrink, .burst] {
            let plain = dismissed(words: nil, style: style)
            let narrow = dismissed(words: TranscriptFixture.window(TranscriptFixture.sentence(0..<2)), style: style)
            let wide = dismissed(words: threeLines, style: style)
            for step in 0...600 {
                let time = 4 + Double(step) / 1000
                let today = plain.frame(at: time)
                #expect(narrow.frame(at: time).loft > 0)
                #expect(narrow.frame(at: time).pill == today.pill)
                #expect(narrow.frame(at: time).secondary == today.secondary)
                let tall = wide.frame(at: time)
                #expect(tall.pill.center == today.pill.center)
                #expect(tall.pill.size.height == today.pill.size.height)
                #expect(tall.secondary.center.y == today.secondary.center.y)
                #expect(tall.secondary.size == today.secondary.size)
            }
        }
    }

    @Test func tallBodyLeavesAsTheSameBead() {
        var timeline = presented()
        timeline.setWords(threeLines, at: 1)
        timeline.dismiss(at: 4)
        var loft = timeline.frame(at: 4).loft
        for step in 1...500 {
            let next = timeline.frame(at: 4 + Double(step) / 1000).loft
            #expect(next <= loft)
            loft = next
        }
        let bead = timeline.frame(at: 4.5).outline
        #expect(loft < 0.01)
        #expect(abs(bead.size.width - bead.size.height) < 0.05)
    }

    @Test func tallBodyStaysInsideTheStageWhileLeaving() {
        let room = CGRect(origin: .zero, size: Curve.stageSize).insetBy(dx: 18, dy: 18)
        for style in [CapsuleTimeline.DismissStyle.shrink, .burst] {
            var timeline = presented()
            timeline.setWords(threeLines, at: 1)
            timeline.dismiss(at: 4, style: style)
            for step in 0...600 {
                #expect(room.contains(timeline.frame(at: 4 + Double(step) / 1000).outline.rect))
            }
        }
    }

    @Test func wordsLeaveAClosingLoftBeforeItsGlassDoes() {
        var timeline = presented()
        timeline.setWords(TranscriptFixture.window(TranscriptFixture.sentence(0..<5)), at: 1)
        timeline.setWords(threeLines, at: 2)
        #expect(timeline.frame(at: 2.1).loftContentOpacity == 1)

        timeline.setWords(TranscriptWindow(), at: 3)
        #expect(timeline.frame(at: 3).loftContentOpacity == 1)
        let closing = timeline.frame(at: 3.2)
        #expect(closing.loftContentOpacity == 0)
        #expect(closing.loft > 10)
        #expect(closing.contentOpacity == 1)

        timeline.setWords(threeLines, at: 3.2)
        #expect(timeline.frame(at: 3.3).loftContentOpacity == 1)
    }

    @Test @MainActor func settledCapsuleStaysSettledWhenAnEventMovesNothing() {
        let motion = CapsuleMotion()
        motion.update(at: 0) { $0.present(size: size, glow: [0.3, 0.12, 0.19], at: $1) }
        motion.update(at: 1) { $0.setWords(TranscriptFixture.window("alpha beta"), at: $1) }
        #expect(!motion.isSettled)

        let settled = motion.timeline.settledTime
        motion.isSettled = true
        motion.update(at: settled + 1) { $0.setWords(TranscriptFixture.window("gamma beta"), at: $1) }
        #expect(motion.isSettled)
        #expect(motion.timeline.settledTime == settled)

        motion.update(at: settled + 2) { $0.setWords(TranscriptFixture.tallest, at: $1) }
        #expect(!motion.isSettled)
    }

    @Test func loftSnapsUnderReduceMotion() {
        var timeline = presented()
        timeline.reduceMotion = true
        timeline.setWords(threeLines, at: 2)
        let frame = timeline.frame(at: 2)
        #expect(frame.loft == tallest.height)
        #expect(frame.pill.size == CGSize(width: tallest.width, height: size.height))
        #expect(frame.pill.center == Curve.restCenter)
        timeline.dismiss(at: 3)
        #expect(timeline.frame(at: 3.05).loft == tallest.height)
    }

    @Test func loftEventsOutsideAPresentationAreIgnored() {
        var early = CapsuleTimeline()
        early.setWords(threeLines, at: 1)
        #expect(early == CapsuleTimeline())

        var timeline = presented()
        timeline.dismiss(at: 2)
        let dismissed = timeline
        timeline.setWords(threeLines, at: 2.1)
        #expect(timeline == dismissed)
    }

    @Test func presentCanStartWithALoft() {
        var together = CapsuleTimeline()
        together.present(size: size, words: threeLines, glow: [0.3, 0.12, 0.19], at: 0)
        var apart = presented()
        apart.setWords(threeLines, at: 0.05)
        for step in 0...240 {
            let time = Double(step) / 120
            #expect(apart.frame(at: time) == together.frame(at: time))
        }
        let settled = together.frame(at: 2)
        #expect(abs(settled.loft - tallest.height) < 0.01)
        #expect(abs(settled.pill.size.width - tallest.width) < 0.01)

        together.dismiss(at: 3)
        together.present(size: size, glow: .zero, at: 4)
        let next = together.frame(at: 6)
        #expect(next.loft == 0)
        #expect(abs(next.pill.size.width - size.width) < 0.01)
    }

    @Test func squircleWithALoftKeepsTheRowRadius() {
        let loft = tallest.height
        let row = Squircle().path(in: CGRect(x: 0, y: 0, width: 290, height: 50))
        let tall = Squircle(loft: loft).path(in: CGRect(x: 0, y: 0, width: 290, height: 50 + loft))
        #expect(tall.contains(CGPoint(x: 2, y: 30)))
        #expect(!tall.contains(CGPoint(x: 2, y: 2)))

        let upperHalf = stride(from: 0.5, to: 290, by: 1).flatMap { x in
            stride(from: 0.5, to: 25, by: 1).map { CGPoint(x: x, y: $0) }
        }
        #expect(upperHalf.allSatisfy { tall.contains($0) == row.contains($0) })
        #expect(upperHalf.allSatisfy {
            tall.contains(CGPoint(x: $0.x, y: $0.y + 25 + loft)) == row.contains(CGPoint(x: $0.x, y: $0.y + 25))
        })
        #expect(stride(from: 25.5, to: 25 + loft, by: 1).allSatisfy { y in
            tall.contains(CGPoint(x: 0.5, y: y)) && tall.contains(CGPoint(x: 289.5, y: y))
        })
    }

    @Test func rowBarsKeepTheDefaultMargin() {
        #expect(WaveformMetrics.capsuleBars(forRowWidth: size.width) == 37)
        #expect(WaveformMetrics.capsuleBars(forRowWidth: tallest.width) == 60)
        #expect(WaveformMetrics.capsuleBars(forRowWidth: 120) == 37)
        for width in stride(from: size.width, through: 400, by: 0.5) {
            let bars = WaveformMetrics.capsuleBars(forRowWidth: width)
            let drawn = WaveformMetrics.floating.width(bars: bars)
            #expect(drawn <= width - 52 && drawn > width - 56)
            #expect(WaveformMetrics.floatingRecording.width(bars: bars) == drawn)
        }
    }

    @Test func rowDrawsTheBarsThatFitInPairs() {
        for bars in 37 ... 60 {
            let full = WaveformMetrics.floatingRecording.width(bars: bars) + 52
            #expect(WaveformMetrics.capsuleBars(forRowWidth: full) == bars)
            #expect(WaveformMetrics.fittedCapsuleBars(of: bars, inRowWidth: full - 0.001) == bars)
            var last = 0
            for width in stride(from: 0, through: full + 40, by: 0.5) {
                let shown = WaveformMetrics.fittedCapsuleBars(of: bars, inRowWidth: width)
                let drawn = WaveformMetrics.floatingRecording.width(bars: shown)
                #expect((bars - shown).isMultiple(of: 2))
                if width < size.width {
                    #expect(shown == (bars.isMultiple(of: 2) ? 38 : 37))
                } else if width < full {
                    #expect(drawn <= width - 48 && drawn > width - 56)
                } else {
                    #expect(shown == bars)
                }
                #expect(shown >= last)
                last = shown
            }
            #expect(last == bars)
        }
    }

    @Test func recordingRowGrowsAndShrinksWithThePill() {
        func fits(_ frame: CapsuleFrame) -> Bool {
            let room = max(frame.pill.size.width, size.width)
            return WaveformMetrics.floatingRecording.width(bars: frame.fittedRowBars) < room - 47.99
        }
        var timeline = presented()
        #expect(timeline.frame(at: 2).targetRowBars == 37)
        #expect(timeline.frame(at: 2).fittedRowBars == 37)
        timeline.setWords(threeLines, at: 2)
        var last = 37
        for step in 0 ... 240 {
            let frame = timeline.frame(at: 2 + Double(step) / 120)
            #expect(frame.targetRowBars == 60)
            #expect(fits(frame))
            #expect(frame.fittedRowBars >= last)
            last = frame.fittedRowBars
        }
        #expect(timeline.frame(at: 2.05).fittedRowBars < 60)
        #expect(timeline.frame(at: timeline.settledTime).fittedRowBars == 60)

        var still = timeline
        still.reduceMotion = true
        #expect(still.frame(at: 2).fittedRowBars == 60)

        timeline.dismiss(at: 5)
        for step in 0 ... 60 {
            let frame = timeline.frame(at: 5 + Double(step) / 120)
            #expect(frame.targetRowBars == 60)
            #expect(fits(frame))
            #expect(frame.fittedRowBars.isMultiple(of: 2))
        }
        #expect(timeline.frame(at: 5.2).fittedRowBars == 38)
    }

    @MainActor
    @Test func waveformKeepsItsNewestSamplesWhenBarsGrow() async {
        let model = LiveWaveformModel(sampleCount: 37)
        model.updateLevel(0.8)
        let sampling = Task { await model.run(sampleInterval: .milliseconds(1)) }
        for _ in 0..<2000 where model.samples.allSatisfy({ $0 == 0 }) {
            try? await Task.sleep(for: .milliseconds(1))
        }
        sampling.cancel()
        await sampling.value
        let heard = model.samples
        #expect(heard.contains { $0 > 0 })

        model.padHistory(to: 60)
        #expect(model.samples.count == 60)
        #expect(Array(model.samples.suffix(37)) == heard)
        #expect(model.samples.prefix(23).allSatisfy { $0 == 0 })

        model.padHistory(to: 37)
        #expect(model.samples.count == 60)
    }

    @Test func wordsShowOnlyForTextInATranscriptPhase() {
        typealias Words = CapsuleStage.Words
        #expect(Words(phase: .recording, text: "hello") == .live("hello"))
        #expect(Words(phase: .refining, text: "hello") == .live("hello"))
        #expect(Words(phase: .recording, text: "") == .closed)
        #expect(Words(phase: .recording, text: " \n") == .closed)
        #expect(Words(phase: .copiedToClipboard, text: "hello") == .closed)
        #expect(Words(phase: .hidden, text: "hello") == .leavingWithTheCapsule)
        #expect(Words(phase: .hidden, text: "") == .leavingWithTheCapsule)
    }

    @Test func transcriptShowsInTheSixPhases() {
        let shown: [FloatingCapsuleState.Phase] = [
            .recording, .confirmCancel, .trimming, .speeding, .transcribing, .refining,
        ]
        let others: [FloatingCapsuleState.Phase] = [
            .hidden, .copiedToClipboard, .accessibilityPrompt, .accessibilityEnabled, .error("x"),
        ]
        #expect(shown.allSatisfy { $0.showsTranscript })
        #expect(!others.contains { $0.showsTranscript })
    }

    @Test func transcriptToneFollowsThePhase() {
        typealias Tone = CapsuleTranscriptView.Tone
        func tone(_ phase: FloatingCapsuleState.Phase, time: Double = 0, reduceMotion: Bool = false) -> Tone {
            Tone(phase: phase, time: time, reduceMotion: reduceMotion)
        }
        #expect(tone(.recording) == .live)
        #expect(tone(.confirmCancel, reduceMotion: true) == .live)
        #expect(tone(.trimming) == .dimmed)
        #expect(tone(.speeding) == .dimmed)
        #expect(tone(.transcribing, time: 3) == .dimmed)
        #expect(tone(.copiedToClipboard) == .dimmed)
        #expect(tone(.refining) == .refining(sweep: 0))
        #expect(tone(.refining, time: Tone.sweepPeriod / 2) == .refining(sweep: 0.5))
        #expect(tone(.refining, time: Tone.sweepPeriod * 2.5) == .refining(sweep: 0.5))
        #expect(tone(.refining, time: 2, reduceMotion: true) == .refiningStill)
    }
}
