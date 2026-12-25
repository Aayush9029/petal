import CoreGraphics
import SwiftUI
import Testing
@testable import UI

private typealias Metrics = TranscriptWindow.Metrics
private typealias Fixture = TranscriptFixture

private struct WordsProbe {
    struct Sample {
        var time: Double
        var frame: CapsuleFrame
        var shown: TranscriptWindow

        var words: TranscriptPose { frame.words }

        var room: CGRect {
            let leaving = shown.lines.isEmpty || frame.isDismissing
            return CGRect(origin: .zero, size: words.size)
                .insetBy(dx: leaving ? 0 : Metrics.sideInset - Metrics.overhang, dy: 0)
        }

        var broken: [String] {
            let lines = words.lines
            let ids = lines.map(\.text.id)
            let room = room.insetBy(dx: -1e-9, dy: -1e-9)
            let checks: KeyValuePairs<String, Bool> = [
                "one place": shown.lines.isEmpty || ids == shown.lines.map(\.id),
                "ascending": zip(ids, ids.dropFirst()).allSatisfy { $0 < $1 },
                "pitch": zip(lines, lines.dropFirst()).allSatisfy { upper, lower in
                    let pitch = CGFloat(lower.text.id - upper.text.id) * Metrics.lineHeight
                    return abs(lower.box.minY - upper.box.minY - pitch) < 1e-9
                },
                "aligned": lines.allSatisfy { $0.box.minX == words.block.minX },
                "centred": lines.isEmpty || abs(words.block.midX - words.size.width / 2) < 1e-9,
                "inside the room": lines.allSatisfy { $0.inked.isEmpty || room.contains($0.inked) },
                "inked when roomy": lines.allSatisfy { !room.contains($0.box) || $0.inked.width > 0 },
                "feathered at the reveal": lines.allSatisfy {
                    $0.feather == 0 || $0.inked.maxX <= $0.box.maxX + Metrics.overhang + 1e-9
                },
                "loft size": words.size == frame.loftBlob.size,
                "finite": words.isFinite,
                "feather is not negative": lines.allSatisfy { $0.feather >= 0 },
            ]
            return checks.filter { !$0.value }.map(\.key)
        }
    }

    static let step = 1.0 / 120

    private(set) var timeline = CapsuleTimeline()
    private(set) var window = TranscriptWindow()
    private(set) var samples: [Sample] = []
    private var shown = TranscriptWindow()
    private let origin: Double
    private var recorded = 0

    init(presentedAt time: Double = 0, reduceMotion: Bool = false) {
        timeline.reduceMotion = reduceMotion
        timeline.present(size: CapsuleTimeline.defaultSize, glow: .zero, at: time)
        origin = time
    }

    var breaks: [String] {
        Array(samples.lazy.filter { !$0.broken.isEmpty }.prefix(3).map {
            "t=\($0.time): \($0.broken.joined(separator: ", "))"
        })
    }

    mutating func say(_ text: String, at time: Double) {
        window.update(text, cutting: Fixture.fixedWidth)
        show(window, at: time)
    }

    mutating func close(at time: Double) {
        show(TranscriptWindow(), at: time)
    }

    private mutating func show(_ window: TranscriptWindow, at time: Double) {
        act(at: time) { $0.setWords(window, at: $1) }
        shown = window
    }

    mutating func act(at time: Double, _ event: (inout CapsuleTimeline, Double) -> Void) {
        run(until: time)
        event(&timeline, time)
    }

    mutating func run(until time: Double) {
        while origin + Double(recorded) * Self.step < time - 1e-9 {
            let now = origin + Double(recorded) * Self.step
            samples.append(Sample(time: now, frame: timeline.frame(at: now), shown: shown))
            recorded += 1
        }
    }

    func sample(at time: Double) -> Sample {
        samples.first { $0.time >= time - 1e-9 } ?? samples[samples.count - 1]
    }

    func samples(from start: Double, to end: Double) -> [Sample] {
        samples.filter { $0.time >= start - 1e-9 && $0.time < end - 1e-9 }
    }
}

private extension CGPoint {
    func isClose(to other: CGPoint) -> Bool { abs(x - other.x) < 1e-6 && abs(y - other.y) < 1e-6 }
}

private extension CGRect {
    var isFinite: Bool { [minX, minY, width, height].allSatisfy(\.isFinite) }

    func isClose(to other: CGRect) -> Bool {
        abs(minX - other.minX) < 1e-6 && abs(minY - other.minY) < 1e-6
            && abs(width - other.width) < 1e-6 && abs(height - other.height) < 1e-6
    }
}

private extension TranscriptPose {
    var isFinite: Bool {
        size.width.isFinite && size.height.isFinite && block.isFinite && lines.allSatisfy {
            $0.box.isFinite && $0.inked.isFinite && $0.feather.isFinite && $0.opacity.isFinite
        }
    }

    var anchored: [CGRect] {
        lines.map { $0.box.offsetBy(dx: -size.width / 2, dy: -size.height) }
    }

    func isClose(to other: TranscriptPose) -> Bool {
        lines.map(\.text) == other.lines.map(\.text)
            && size.width.distance(to: other.size.width).magnitude < 1e-6
            && size.height.distance(to: other.size.height).magnitude < 1e-6
            && zip(lines, other.lines).allSatisfy {
                $0.box.isClose(to: $1.box) && $0.inked.isClose(to: $1.inked)
                    && abs($0.opacity - $1.opacity) < 1e-6 && abs($0.feather - $1.feather) < 1e-6
            }
    }
}

@Suite struct TranscriptMotionTests {
    private static func words(_ count: Int) -> String { Fixture.sentence(0..<count) }

    private static func written(_ probe: WordsProbe, line: Int, at time: Double) -> CGFloat {
        let line = probe.sample(at: time).words.lines[line]
        return line.inked.maxX - line.box.minX
    }

    @Test(arguments: [0.1, 0.25])
    func fastSpeechKeepsWordsAndGlassTogether(gap: Double) {
        var probe = WordsProbe()
        for count in 1...40 {
            probe.say(Self.words(count), at: 3 + Double(count) * gap)
        }
        let end = 3 + 40 * gap + 10
        probe.run(until: end + 0.01)
        #expect(probe.breaks == [])

        var whole = WordsProbe()
        whole.say(Self.words(40), at: 3)
        whole.run(until: end + 0.01)
        #expect(probe.sample(at: end).words.isClose(to: whole.sample(at: end).words))
    }

    @Test func wordJoiningALineWritesFromTheOldEndWithoutMovingOrDimmingShownWords() {
        var probe = WordsProbe()
        probe.say(Self.words(2), at: 3)
        probe.say(Self.words(3), at: 5)
        probe.run(until: 8)
        #expect(probe.breaks == [])

        let before = probe.sample(at: 5 - WordsProbe.step).words.lines[0]
        let event = probe.sample(at: 5).words.lines[0]
        #expect(event.box.origin.isClose(to: before.box.origin))
        #expect(event.feather == 0)

        var leading = probe.sample(at: 5).words.anchored[0].minX
        var written = event.inked.maxX - event.box.minX
        for sample in probe.samples(from: 5, to: 8) {
            let line = sample.words.lines[0]
            #expect(sample.words.anchored[0].minX <= leading + 1e-9)
            #expect(line.inked.maxX - line.box.minX >= written - 1e-9)
            #expect(line.feather <= Metrics.revealFeather)
            #expect(line.inked.maxX - line.feather >= line.box.minX + 114)
            leading = sample.words.anchored[0].minX
            written = line.inked.maxX - line.box.minX
        }
        #expect(probe.samples(from: 5, to: 5.2).contains { $0.words.lines[0].feather > 0 })
        #expect(probe.sample(at: 7.9).words.lines[0].feather == 0)
    }

    @Test func wordIsWrittenAtOnceWhereTheBlockAlreadyHasRoom() {
        func writtenShare(from before: Int, to after: Int, line: Int) -> Double {
            var probe = WordsProbe()
            probe.say(Self.words(before), at: 3)
            probe.say(Self.words(after), at: 5)
            probe.run(until: 5.2)
            #expect(probe.breaks == [])
            let written = { (time: Double) in
                let line = probe.sample(at: time).words.lines[line]
                return line.inked.maxX - line.feather - line.box.minX
            }
            return (written(5.15) - written(5)) / (probe.window.lines[line].width - written(5))
        }
        #expect(writtenShare(from: 5, to: 6, line: 1) > 0.9)
        #expect(writtenShare(from: 2, to: 3, line: 0) < 0.5)
    }

    @Test(arguments: [0.02, 0.1], [false, true])
    func softEdgeFadesWhenARevealEndsBehindTheOpeningGlass(gap: Double, reopened: Bool) throws {
        var probe = WordsProbe()
        var opened = 3.0
        if reopened {
            probe.say(Self.words(2), at: 3)
            probe.close(at: 5)
            opened = 5.1
        }
        probe.say(Self.words(3) + " w " + String(repeating: "x", count: 20), at: opened)
        probe.say(Self.words(4), at: opened + gap)
        probe.run(until: opened + 1.5)
        #expect(probe.breaks == [])
        let samples = probe.samples(from: opened + gap, to: opened + 1.5)
        let feathers = samples.map { $0.words.lines[0].feather }
        let lastSoft = try #require(feathers.lastIndex { $0 > 0 })
        let written = try #require(samples.dropFirst(lastSoft + 1).first, "the soft edge never ends")
        #expect(written.words.lines[0].box.maxX > written.room.maxX, "the reveal ends behind the glass")
        let steepestDrop = zip(feathers, feathers.dropFirst()).map { $0 - $1 }.max() ?? 0
        #expect(steepestDrop < Metrics.revealFeather / 2, "the soft edge lost \(steepestDrop) pt in one frame")
    }

    @Test func wordReturningToAShrunkLineWritesFromItsNewEndWithoutMovingBack() {
        var probe = WordsProbe()
        probe.say(Self.words(3), at: 3)
        probe.say(Self.words(2), at: 5)
        probe.say(Self.words(2) + " wwwwwww", at: 5.05)
        probe.say(Self.words(3), at: 5.1)
        probe.run(until: 6)
        #expect(probe.breaks == [])
        #expect(Self.written(probe, line: 0, at: 5.05) <= 114 + Metrics.overhang)
        let written = probe.samples(from: 5.05, to: 6).map { $0.words.lines[0].inked.maxX - $0.words.lines[0].box.minX }
        #expect(zip(written, written.dropFirst()).allSatisfy { $0 <= $1 + 1e-9 })
        #expect(Self.written(probe, line: 0, at: 5.25) < 165, "the word at 5.1 is written at the rate of the glass")
        #expect(probe.sample(at: 5.9).words.lines[0].inked.maxX >= probe.sample(at: 5.9).words.lines[0].box.maxX)
    }

    @Test func newLinesRiseSmoothlyKeepThreeVisibleAtRestAndScrollBackWhenShortened() {
        var probe = WordsProbe()
        probe.say(Self.words(4), at: 3)
        probe.say(Self.words(5), at: 5)
        probe.say(Self.words(12), at: 5.12)
        probe.say(Self.words(28), at: 6)
        probe.say(Self.words(16), at: 9)
        probe.run(until: 12)
        #expect(probe.breaks == [])

        let wrap = probe.sample(at: 5).words
        #expect(wrap.lines.map(\.text.id) == [0, 1])
        #expect(wrap.lines[1].box.minY == wrap.size.height - Metrics.bottomInset)
        #expect(wrap.lines[1].opacity == 0)

        for sample in probe.samples(from: 6, to: 9) {
            #expect(sample.words.lines.filter { $0.opacity > 0 }.count >= Metrics.visibleLines)
        }
        let beforeShorten = probe.sample(at: 8.9).words.lines
        #expect(beforeShorten.dropLast(Metrics.visibleLines).allSatisfy { $0.opacity == 0 })
        #expect(beforeShorten.suffix(Metrics.visibleLines).allSatisfy { $0.opacity == 1 })

        let newest = probe.samples(from: 9, to: 12).map { $0.words.lines[$0.words.lines.count - 1].box.minY }
        #expect(zip(newest, newest.dropFirst()).allSatisfy { $0 <= $1 + 1e-9 })
        let afterShorten = probe.sample(at: 11.9).words.lines
        #expect(afterShorten.dropLast(Metrics.visibleLines).allSatisfy { $0.opacity == 0 })
        #expect(afterShorten.suffix(Metrics.visibleLines).allSatisfy { $0.opacity == 1 })
    }

    @Test func lineThatLosesItsLastWordShowsThatWordOnce() {
        var probe = WordsProbe()
        probe.say(Self.words(5), at: 3)
        let longer = Fixture.sentence(0..<2) + " w00000002xxxxxx " + Fixture.sentence(3..<5)
        probe.say(longer, at: 5)
        probe.run(until: 8)
        #expect(probe.breaks == [])
        let event = probe.sample(at: 5).words
        let texts = event.lines.map { $0.text.settled + $0.text.fresh }
        #expect(texts == [Fixture.sentence(0..<2) + " w00000002xxxxxx", Fixture.sentence(3..<5)])
        #expect(event.lines[0].box.width == 210)
    }

    @Test func replacedLineIDsAndReduceMotionJumpToTheFinalLayout() {
        var probe = WordsProbe()
        probe.say(Self.words(400), at: 3)
        let epoch = probe.window.epoch
        probe.say("revised " + Fixture.sentence(1..<400), at: 5)
        #expect(probe.window.epoch != epoch)
        probe.run(until: 15.1)
        #expect(probe.breaks == [])
        #expect(probe.sample(at: 5).words.isClose(to: probe.sample(at: 15).words))

        var still = WordsProbe(reduceMotion: true)
        for (time, text) in [(3.0, Self.words(3)), (5.0, Self.words(9)), (7.0, Self.words(5))] {
            still.say(text, at: time)
        }
        still.run(until: 9)
        #expect(still.breaks == [])
        for time in [3.0, 5.0, 7.0] {
            #expect(still.sample(at: time).words == still.sample(at: time + 1.9).words)
        }
    }

    @Test func closingLoftFadesOldWordsAndReopeningStartsFromNewWords() {
        var closing = WordsProbe()
        closing.say(Self.words(12), at: 3)
        closing.close(at: 5)
        closing.run(until: 6)
        #expect(closing.breaks == [])
        let open = closing.sample(at: 5 - WordsProbe.step).words
        let fading = closing.samples(from: 5, to: 6).filter { $0.frame.loftContentOpacity > 0 }
        #expect(fading.count > 10)
        for sample in fading {
            #expect(sample.words.lines.map(\.text) == open.lines.map(\.text))
            #expect(zip(sample.words.anchored, open.anchored).allSatisfy { $0.isClose(to: $1) })
        }

        var reopened = WordsProbe()
        reopened.say(Self.words(11), at: 3)
        reopened.close(at: 5)
        reopened.say(Self.words(16), at: 5.1)
        reopened.run(until: 8)
        #expect(reopened.breaks == [])
        let rest = reopened.sample(at: 7.9).words
        for sample in reopened.samples(from: 5.1, to: 8) {
            #expect(sample.words.lines.map(\.text) == reopened.window.lines)
            #expect(zip(sample.words.anchored, rest.anchored).allSatisfy { $0.isClose(to: $1) })
        }
    }

    @Test func randomEditsNeverBreakThePose() {
        var seed: UInt64 = 0x2545_F491_4F6C_DD1D
        func random(_ range: Range<Int>) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return range.lowerBound + Int((seed >> 33) % UInt64(range.count))
        }
        var probe = WordsProbe()
        var words: [String] = []
        var time = 1.0
        for _ in 0..<160 {
            time += Double(random(30..<400)) / 1000
            let newWord = { String(repeating: "m", count: random(1..<14)) }
            switch random(0..<20) {
            case 0..<8:
                words.append(newWord())
            case 8..<10:
                words += (0..<random(3..<14)).map { _ in newWord() }
            case 10..<13 where !words.isEmpty:
                words[words.count - 1 - random(0..<min(words.count, 12))] = newWord()
            case 13..<15 where !words.isEmpty:
                words.removeLast(random(1..<min(words.count, 9) + 1))
            case 15:
                let row = CGSize(width: [198, 240, 320][random(0..<3)], height: CapsuleChoreography.pillHeight)
                probe.act(at: time) { $0.resize(to: row, at: $1) }
                continue
            case 16:
                probe.act(at: time) { $0.pulse(at: $1) }
                continue
            case 17:
                probe.say(" ", at: time)
                continue
            default:
                break
            }
            probe.say(words.joined(separator: " "), at: time)
        }
        probe.run(until: time + 1)
        #expect(probe.samples.count > 2000)
        #expect(probe.breaks == [])
    }

    @Test @MainActor func wordsViewTakesTheSizeOfItsWordsArea() {
        var probe = WordsProbe()
        probe.say(Self.words(1), at: 3)
        probe.run(until: 5)
        let pose = probe.sample(at: 4.9).words
        let size = NSHostingView(rootView: CapsuleTranscriptView(pose: pose, tone: .live)).fittingSize
        #expect(pose.size.width < Metrics.maxFootprint.width && pose.size.height < Metrics.maxFootprint.height)
        #expect(abs(size.width - pose.size.width) < 0.5 && abs(size.height - pose.size.height) < 0.5)
    }

    @Test @MainActor func wordsAreDrawnOnTheSamePixelsWhateverTheSizeOfTheWordsArea() throws {
        let line = Fixture.window(Self.words(2)).lines[0]
        func pixels(in loft: CGSize) throws -> Data {
            let box = CGRect(
                x: (loft.width - line.width) / 2,
                y: loft.height - Metrics.bottomInset - Metrics.lineHeight,
                width: line.width,
                height: Metrics.lineHeight
            )
            let pose = TranscriptPose(
                size: loft,
                block: CGRect(x: box.minX, y: 0, width: line.width, height: loft.height),
                lines: [.init(text: line, box: box, inked: CGRect(origin: .zero, size: loft), feather: 0, opacity: 1)]
            )
            let renderer = ImageRenderer(
                content: CapsuleTranscriptView(pose: pose, tone: .live).frame(width: 320, height: 80, alignment: .bottom)
            )
            renderer.scale = 2
            return try #require(renderer.cgImage?.dataProvider?.data) as Data
        }
        let reference = try pixels(in: CGSize(width: 200, height: 30))
        #expect(reference.contains { $0 != 0 })
        for loft in [CGSize(width: 200.5, height: 30), CGSize(width: 201.25, height: 37.5), CGSize(width: 288.75, height: 62)] {
            #expect(try pixels(in: loft) == reference, "words area \(loft.width) by \(loft.height)")
        }
    }

    @Test @MainActor func aWordWakesASettledCapsuleWhileSameWidthRevisionsMoveNothing() {
        let motion = CapsuleMotion()
        motion.update(at: 0) { $0.present(size: CapsuleTimeline.defaultSize, glow: .zero, at: $1) }
        var window = Fixture.window(Self.words(9))
        motion.update(at: 1) { $0.setWords(window, at: $1) }
        let settled = motion.timeline.settledTime
        let glass = motion.timeline.frame(at: settled)
        motion.isSettled = true

        window.update(Fixture.word(99) + " " + Fixture.sentence(1..<9), cutting: Fixture.fixedWidth)
        motion.update(at: settled + 0.5) { $0.setWords(window, at: $1) }
        #expect(motion.isSettled)

        window.update(Fixture.word(99) + " " + Fixture.sentence(1..<10), cutting: Fixture.fixedWidth)
        motion.update(at: settled + 1) { $0.setWords(window, at: $1) }
        #expect(!motion.isSettled)
        let moving = motion.timeline.frame(at: settled + 1.05)
        #expect(abs(moving.pill.size.width - glass.pill.size.width) < 1e-6)
        #expect(abs(moving.loft - glass.loft) < 1e-6)
    }
}
