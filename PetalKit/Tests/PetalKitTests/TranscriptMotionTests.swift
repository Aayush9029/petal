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

    @Test(arguments: [0.1, 0.15, 0.25])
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

    @Test func singleLineStaysCentredWhileTheCapsuleHugsIt() {
        var probe = WordsProbe()
        for count in 1...4 {
            probe.say(Self.words(count), at: Double(count) * 3)
        }
        probe.run(until: 15)
        #expect(probe.breaks == [])
        for count in 1...4 {
            let rest = probe.sample(at: Double(count) * 3 + 2.9)
            let line = rest.words.lines[0]
            let width = CGFloat(60 * count - 6)
            #expect(line.box.width == width)
            #expect(abs(rest.frame.pill.size.width - max(CapsuleTimeline.defaultSize.width, width + 40)) < 1e-6)
            #expect(line.inked.minX <= line.box.minX && line.inked.maxX >= line.box.maxX)
            #expect(line.feather == 0)
        }
    }

    @Test func wordJoiningALineMovesNothingAtTheEventAndWritesFromTheOldEnd() {
        var probe = WordsProbe()
        probe.say(Self.words(2), at: 3)
        probe.say(Self.words(3), at: 5)
        probe.run(until: 8)
        #expect(probe.breaks == [])

        let before = probe.sample(at: 5 - WordsProbe.step).words.lines[0]
        let event = probe.sample(at: 5).words.lines[0]
        #expect(event.box.origin.isClose(to: before.box.origin))
        #expect(abs(event.inked.minX - before.inked.minX) < 1e-6)
        #expect(event.inked.maxX >= event.box.minX + 114)
        #expect(event.feather == 0)

        let start = probe.sample(at: 5).words.anchored[0].minX
        var leading = start
        var written = event.inked.maxX - event.box.minX
        for sample in probe.samples(from: 5, to: 8) {
            let line = sample.words.lines[0]
            #expect(sample.words.anchored[0].minX <= leading + 1e-9)
            #expect(line.inked.maxX - line.box.minX >= written - 1e-9)
            #expect(line.inked.maxX - line.feather >= line.box.minX + 114)
            leading = sample.words.anchored[0].minX
            written = line.inked.maxX - line.box.minX
        }
        #expect(abs(start - leading - 30) < 1e-6)
    }

    @Test func wordOnAWrappedLineIsWrittenNotSwapped() {
        var probe = WordsProbe()
        probe.say(Self.words(5), at: 3)
        probe.say(Self.words(6), at: 5)
        probe.run(until: 8)
        #expect(probe.breaks == [])

        let before = probe.sample(at: 5 - WordsProbe.step).words
        for sample in probe.samples(from: 5, to: 8) {
            #expect(zip(sample.words.lines, before.lines).allSatisfy { $0.box.origin.isClose(to: $1.box.origin) })
        }
        let newest = { (time: Double) in probe.sample(at: time).words.lines[1] }
        #expect(newest(5).inked.maxX <= newest(5).box.minX + 54 + Metrics.overhang + 1e-9)
        let midway = newest(5.05).inked.maxX - newest(5.05).box.minX
        #expect(midway > 56 && midway < 113)
        #expect(newest(7.9).inked.maxX >= newest(7.9).box.maxX)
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

    @Test(arguments: [
        [(5.0, TranscriptMotionTests.words(6))],
        [(5.0, TranscriptMotionTests.words(5)), (5.1, "w0000000000 " + Fixture.sentence(1..<5))],
    ])
    func wordWrittenWhileTheGlassWidensKeepsASoftEdge(script: [(Double, String)]) {
        var probe = WordsProbe()
        probe.say(Self.words(3), at: 3)
        for (time, text) in script { probe.say(text, at: time) }
        probe.run(until: 6)
        #expect(probe.breaks == [])
        let last = script[script.count - 1].0
        let hidden = probe.samples(from: last + 2 * WordsProbe.step, to: 6).filter {
            $0.words.lines[0].box.maxX + Metrics.overhang > $0.room.maxX + 1
        }
        #expect(!hidden.isEmpty)
        #expect(hidden.allSatisfy { $0.words.lines[0].feather > 0 })
    }

    @Test func firstWordsAreInPlaceWithoutASnapFromTheCaller() {
        let window = Fixture.window(Self.words(6))
        var plain = TranscriptTimeline()
        plain.show(window, at: 1, snap: false)
        var snapped = TranscriptTimeline()
        snapped.show(window, at: 1, snap: true)
        for time in [1, 1.1, 2] {
            let pose = plain.pose(at: time, in: window.footprint, still: false, leaving: false)
            #expect(pose == snapped.pose(at: time, in: window.footprint, still: false, leaving: false))
        }
    }

    @Test(arguments: [0.02, 0.05, 0.1], [false, true])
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

    @Test func wordThatReturnsBeforeTheBlockHasMovedIsWrittenAtOnce() {
        var probe = WordsProbe()
        probe.say(Self.words(3), at: 3)
        probe.say(String(Self.words(3).dropLast(2)), at: 5)
        let returned = 5 + WordsProbe.step
        probe.say(Self.words(3), at: returned)
        probe.run(until: 6)
        #expect(probe.breaks == [])
        let written = { (time: Double) in
            let line = probe.sample(at: time).words.lines[0]
            return line.inked.maxX - line.feather - line.box.minX
        }
        let share = (written(returned + 0.15) - written(returned)) / (probe.window.lines[0].width - written(returned))
        #expect(share > 0.9)
    }

    @Test func softEdgeNeverReachesBackOverInkThatWasAlreadyWritten() {
        var probe = WordsProbe()
        let secondLine = " " + String(repeating: "x", count: 20)
        probe.say(Self.words(3) + " wwwww" + secondLine, at: 3)
        let alreadyWritten = probe.window.lines[0].width
        probe.say(Self.words(4) + secondLine, at: 3.05)
        probe.run(until: 4)
        #expect(probe.breaks == [])
        let soft = probe.samples(from: 3.05, to: 4).map { $0.words.lines[0] }.filter { $0.feather > 0 }
        #expect(!soft.isEmpty)
        #expect(soft.allSatisfy { $0.inked.maxX - Metrics.overhang - $0.feather >= $0.box.minX + alreadyWritten - 1e-9 })
    }

    @Test(arguments: [0.4, 1, 2])
    func revealEdgeIsSoftWhenTheGlassTrailsTheLine(gap: Double) {
        var probe = WordsProbe()
        probe.say(Self.words(3), at: 3)
        probe.say(Self.words(4), at: 3 + gap)
        probe.run(until: 4 + gap)
        #expect(probe.breaks == [])
        let writing = probe.samples(from: 3.05 + gap, to: 3.2 + gap)
        #expect(writing.allSatisfy { $0.words.lines[0].feather > 0 })
    }

    @Test func newLineRisesFromBelowTheLoft() {
        var probe = WordsProbe()
        probe.say(Self.words(4), at: 3)
        probe.say(Self.words(5), at: 5)
        probe.run(until: 8)
        #expect(probe.breaks == [])

        let before = probe.sample(at: 5 - WordsProbe.step).words
        let event = probe.sample(at: 5).words
        #expect(event.lines.map(\.text.id) == [0, 1])
        #expect(event.lines[0].box.origin.isClose(to: before.lines[0].box.origin))
        #expect(event.lines[1].box.minY == event.size.height - Metrics.bottomInset)
        #expect(event.lines[1].opacity == 0)
        for sample in probe.samples(from: 5, to: 8) {
            #expect(sample.words.lines.allSatisfy { $0.inked.isEmpty || $0.inked.maxY <= sample.words.size.height })
        }
        let rest = probe.sample(at: 7.9).words
        #expect(abs(rest.lines[1].box.maxY - (rest.size.height - Metrics.bottomInset)) < 1e-6)
        #expect(rest.lines.allSatisfy { $0.opacity == 1 })
    }

    @Test(arguments: [
        [(4.0, 5), (6.0, 9)],
        [(4.0, 9)],
        [(4.0, 5), (4.12, 9), (4.3, 13), (4.42, 17), (4.5, 26)],
    ])
    func topLineKeepsItsInsetWhileTheGlassGrows(script: [(Double, Int)]) {
        var probe = WordsProbe()
        probe.say(Self.words(1), at: 1)
        for (time, count) in script {
            probe.say(Self.words(count), at: time)
        }
        probe.run(until: 8)
        #expect(probe.breaks == [])
        for sample in probe.samples(from: 4, to: 8) {
            let newest = sample.shown.lines[sample.shown.lines.count - 1].id
            for line in sample.words.lines where line.text.id > newest - Metrics.visibleLines {
                #expect(line.box.minY >= Metrics.topInset - 1e-6)
            }
        }
    }

    @Test func fastWrapsStackWithoutAJump() {
        var probe = WordsProbe()
        probe.say(Self.words(12), at: 3)
        probe.say(Self.words(13), at: 5)
        probe.say(Self.words(17), at: 5.12)
        probe.run(until: 7)
        #expect(probe.breaks == [])
        for (earlier, later) in zip(probe.samples, probe.samples.dropFirst()) where earlier.time >= 4.9 {
            for line in earlier.words.lines where line.opacity > 0 {
                let next = later.words.lines.first { $0.text.id == line.text.id }
                #expect(next != nil)
                #expect(abs((next?.opacity ?? 0) - line.opacity) < 0.2)
            }
        }
    }

    @Test func revealNeverDimsWordsAlreadyShown() {
        var probe = WordsProbe()
        probe.say(Self.words(1), at: 3)
        probe.say(Self.words(2), at: 5)
        probe.say(Self.words(3), at: 5.15)
        probe.run(until: 8)
        #expect(probe.sample(at: 5).words.lines[0].feather == 0)
        #expect(probe.sample(at: 5.15).words.lines[0].feather == 0)
        for sample in probe.samples(from: 5, to: 8) {
            let line = sample.words.lines[0]
            #expect(line.feather <= Metrics.revealFeather)
            #expect(line.inked.maxX - line.feather >= line.box.minX + 54)
        }
        #expect(probe.samples(from: 5, to: 5.15).contains { $0.words.lines[0].feather > 0 })
        #expect(probe.sample(at: 7.9).words.lines[0].feather == 0)
    }

    @Test func glyphsAreNotCutAtTheLineBox() {
        var probe = WordsProbe()
        probe.say(Self.words(9), at: 3)
        probe.run(until: 6)
        let rest = probe.sample(at: 5.9).words
        #expect(rest.lines.allSatisfy { $0.inked.minY == 0 && $0.inked.maxY == rest.size.height })
    }

    @Test func wordThatReturnsToAShrunkLineIsWrittenAgain() {
        var probe = WordsProbe()
        probe.say(Self.words(3), at: 3)
        probe.say(Self.words(2), at: 5)
        probe.say(Self.words(3), at: 5.1)
        probe.run(until: 6)
        #expect(probe.breaks == [])
        let line = probe.sample(at: 5.1).words.lines[0]
        #expect(line.inked.maxX - line.box.minX <= 114 + Metrics.overhang)
        let rest = probe.sample(at: 5.9).words.lines[0]
        #expect(rest.inked.maxX >= rest.box.maxX)
    }

    @Test func wordThatReturnsAfterTwoUpdatesInOneInstantIsWrittenFromTheLineEnd() {
        var probe = WordsProbe()
        probe.say(Self.words(6), at: 3)
        probe.say(Self.words(7), at: 5)
        probe.say(Self.words(5), at: 5)
        probe.say(Self.words(6), at: 5.1)
        probe.run(until: 6)
        #expect(probe.breaks == [])
        #expect(Self.written(probe, line: 1, at: 5.1) <= 54 + Metrics.overhang)
    }

    private static func written(_ probe: WordsProbe, line: Int, at time: Double) -> CGFloat {
        let line = probe.sample(at: time).words.lines[line]
        return line.inked.maxX - line.box.minX
    }

    @Test func revealThatChangesRateNeverMovesBack() {
        var probe = WordsProbe()
        probe.say(Self.words(3), at: 3)
        probe.say(Self.words(2), at: 5)
        probe.say(Self.words(2) + " wwwwwww", at: 5.05)
        probe.say(Self.words(3), at: 5.1)
        probe.run(until: 6)
        #expect(probe.breaks == [])
        let written = probe.samples(from: 5.05, to: 6).map { $0.words.lines[0].inked.maxX - $0.words.lines[0].box.minX }
        #expect(zip(written, written.dropFirst()).allSatisfy { $0 <= $1 + 1e-9 })
        #expect(Self.written(probe, line: 0, at: 5.25) < 165, "the word at 5.1 is written at the rate of the glass")
    }

    @Test func revealInFlightKeepsItsRateWhenAnotherLineIsWritten() {
        var probe = WordsProbe()
        probe.say(Self.words(3), at: 3)
        probe.say(Self.words(6), at: 5)
        probe.say(Self.words(7), at: 5.3)
        probe.run(until: 6)
        #expect(probe.breaks == [])
        #expect(abs(Self.written(probe, line: 0, at: 5.3) - Self.written(probe, line: 0, at: 5.3 - WordsProbe.step)) < 3)
    }

    @Test func revisionThatKeepsEveryWidthMovesNothing() {
        var probe = WordsProbe()
        probe.say(Self.words(6), at: 3)
        probe.run(until: 8)
        let settled = probe.timeline.settledTime
        probe.say(Fixture.word(99) + " " + Fixture.sentence(1..<6), at: 8)
        probe.run(until: 9)
        let before = probe.sample(at: 8 - WordsProbe.step).words
        let after = probe.sample(at: 8).words
        #expect(after.lines.map(\.text) != before.lines.map(\.text))
        #expect(after.lines.map(\.box) == before.lines.map(\.box))
        #expect(after.lines.map(\.inked) == before.lines.map(\.inked))
        #expect(probe.timeline.settledTime == settled)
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

    @Test func shorterTextScrollsBackWithoutOverlap() {
        var probe = WordsProbe()
        probe.say(Self.words(24), at: 3)
        probe.say(Self.words(16), at: 5)
        probe.run(until: 8)
        #expect(probe.breaks == [])
        let newest = probe.samples(from: 5, to: 8).map { $0.words.lines[$0.words.lines.count - 1].box.minY }
        #expect(zip(newest, newest.dropFirst()).allSatisfy { $0 <= $1 + 1e-9 })
        #expect(probe.sample(at: 7.9).words.lines.map(\.opacity) == [1, 1, 1])
    }

    @Test(arguments: [16, 20])
    func onlyTheThreeNewestLinesShowAtRest(count: Int) {
        var probe = WordsProbe()
        probe.say(Self.words(12), at: 3)
        probe.say(Self.words(count), at: 5)
        probe.run(until: 9)
        #expect(probe.breaks == [])
        let lines = probe.sample(at: 8.9).words.lines
        #expect(lines.count > Metrics.visibleLines)
        #expect(lines.dropLast(Metrics.visibleLines).allSatisfy { $0.opacity == 0 })
        #expect(lines.suffix(Metrics.visibleLines).allSatisfy { $0.opacity == 1 })
    }

    @Test func fourNewLinesAtOnceKeepThreeLinesShowing() {
        var probe = WordsProbe()
        probe.say(Self.words(12), at: 3)
        probe.say(Self.words(28), at: 5)
        probe.run(until: 8)
        #expect(probe.breaks == [])
        #expect(probe.sample(at: 5).shown.lines.last?.id == 6)
        for sample in probe.samples(from: 5, to: 8) {
            #expect(sample.words.lines.filter { $0.opacity > 0 }.count >= Metrics.visibleLines)
        }
    }

    @Test func replacedLineIDsJumpToTheFinalLayout() {
        var probe = WordsProbe()
        probe.say(Self.words(400), at: 3)
        let epoch = probe.window.epoch
        probe.say("revised " + Fixture.sentence(1..<400), at: 5)
        #expect(probe.window.epoch != epoch)
        probe.run(until: 15.1)
        #expect(probe.breaks == [])
        #expect(probe.sample(at: 5).words.isClose(to: probe.sample(at: 15).words))
    }

    @Test func reduceMotionShowsTheFinalLayoutAtOnce() {
        var probe = WordsProbe(reduceMotion: true)
        let script = [(3.0, Self.words(3)), (5.0, Self.words(4)), (7.0, Self.words(9)), (9.0, Self.words(5))]
        for (time, text) in script {
            probe.say(text, at: time)
        }
        probe.run(until: 11)
        #expect(probe.breaks == [])
        for (time, _) in script {
            #expect(probe.sample(at: time).words == probe.sample(at: time + 1.9).words)
        }
    }

    @Test(arguments: [1, 12])
    func firstWordsArriveInPlaceWhileTheLoftOpens(count: Int) {
        var probe = WordsProbe()
        probe.say(Self.words(count), at: 3)
        probe.run(until: 6)
        #expect(probe.breaks == [])
        let rest = probe.sample(at: 5.9).words.anchored
        for sample in probe.samples(from: 3, to: 6) {
            #expect(zip(sample.words.anchored, rest).allSatisfy { $0.isClose(to: $1) })
        }
        #expect(probe.sample(at: 3).words.lines.allSatisfy { $0.inked.isEmpty })
    }

    @Test func closingLoftKeepsItsWordsUntilTheyHaveFaded() {
        var probe = WordsProbe()
        probe.say(Self.words(12), at: 3)
        probe.close(at: 5)
        probe.run(until: 6)
        #expect(probe.breaks == [])
        let open = probe.sample(at: 5 - WordsProbe.step).words
        let fading = probe.samples(from: 5, to: 6).filter { $0.frame.loftContentOpacity > 0 }
        #expect(fading.count > 10)
        for sample in fading {
            #expect(sample.words.lines.map(\.text) == open.lines.map(\.text))
            #expect(zip(sample.words.anchored, open.anchored).allSatisfy { $0.isClose(to: $1) })
            for line in sample.words.lines where !line.inked.isEmpty {
                #expect(abs(line.inked.minX - max(line.box.minX - Metrics.overhang, 0)) < 1e-9)
                #expect(abs(line.inked.maxX - sample.words.size.width) < 1e-9)
            }
        }
    }

    @Test func reopenedLoftStartsFromTheNewWords() {
        var probe = WordsProbe()
        probe.say(Self.words(11), at: 3)
        probe.close(at: 5)
        probe.say(Self.words(16), at: 5.1)
        probe.run(until: 8)
        #expect(probe.breaks == [])
        let rest = probe.sample(at: 7.9).words
        for sample in probe.samples(from: 5.1, to: 8) {
            #expect(sample.words.lines.map(\.text) == probe.window.lines)
            #expect(zip(sample.words.anchored, rest.anchored).allSatisfy { $0.isClose(to: $1) })
            #expect(sample.words.lines.map(\.opacity) == rest.lines.map(\.opacity))
            #expect(sample.words.lines.allSatisfy {
                $0.feather == 0 && ($0.inked.isEmpty || abs($0.inked.maxX - sample.room.maxX) < 1e-9)
            })
        }
    }

    @Test func sameWindowTwiceChangesNothing() {
        var probe = WordsProbe()
        probe.say(Self.words(9), at: 3)
        probe.say(Self.words(10), at: 5)
        let once = probe.timeline
        let window = probe.window
        probe.act(at: 5.05) { $0.setWords(window, at: $1) }
        #expect(probe.timeline == once)
    }

    @Test func wordsSettleBeforeTheGlass() {
        var probe = WordsProbe()
        probe.say(Self.words(9), at: 3)
        probe.say(Self.words(10), at: 4)
        probe.say(Self.words(13), at: 4.1)
        let settled = probe.timeline.settledTime
        #expect(probe.timeline.frame(at: settled).words.isClose(to: probe.timeline.frame(at: settled + 10).words))
    }

    @Test func everyPoseValueIsFinite() {
        var probe = WordsProbe()
        probe.run(until: 2)
        probe.say(Self.words(1), at: 2.05)
        probe.say(Self.words(5), at: 3)
        probe.say(Self.words(400), at: 4)
        probe.say("revised " + Fixture.sentence(1..<400), at: 5)
        probe.say(" ", at: 6)
        probe.say(Self.words(3), at: 6.5)
        probe.run(until: 8)
        #expect(probe.breaks == [])

        var presented = CapsuleTimeline()
        presented.present(size: CapsuleTimeline.defaultSize, words: Fixture.tallest, glow: .zero, at: 0)
        #expect((0..<120).allSatisfy { presented.frame(at: Double($0) / 60).words.isFinite })
        #expect(CapsuleTimeline().frame(at: 1).words == .empty)
    }

    @Test func rowResizeDuringARevealCannotPushInkPastTheInset() {
        var probe = WordsProbe()
        probe.say(Self.words(3), at: 3)
        probe.say(Self.words(4), at: 5)
        probe.act(at: 5.05) { $0.resize(to: CGSize(width: 280, height: CapsuleChoreography.pillHeight), at: $1) }
        probe.run(until: 7)
        #expect(probe.breaks == [])
        #expect(probe.samples.contains { $0.words.block.width + 2 * Metrics.sideInset > $0.words.size.width + 1 })
    }

    @Test func wordsStayInTheirLoftThroughPulseSplitAndBothDismissals() {
        for style in [CapsuleTimeline.DismissStyle.shrink, .burst] {
            var probe = WordsProbe()
            probe.say(Self.words(9), at: 3)
            probe.act(at: 4) { $0.pulse(at: $1) }
            probe.say(Self.words(10), at: 4.05)
            probe.act(at: 5) { $0.setSplit(true, at: $1) }
            probe.say(Self.words(14), at: 5.1)
            probe.act(at: 5.2) { $0.dismiss(at: $1, style: style) }
            probe.run(until: 6)
            #expect(probe.breaks == [])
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
        let sizes = [CGSize(width: 200.5, height: 30), CGSize(width: 201.25, height: 37.5), CGSize(width: 233, height: 46),
                     CGSize(width: 288.75, height: 62)]
        for loft in sizes {
            #expect(try pixels(in: loft) == reference, "words area \(loft.width) by \(loft.height)")
        }
    }

    @Test @MainActor func aWordWakesASettledCapsuleWhenTheGlassStaysStill() {
        let motion = CapsuleMotion()
        motion.update(at: 0) { $0.present(size: CapsuleTimeline.defaultSize, glow: .zero, at: $1) }
        var window = Fixture.window(Self.words(9))
        motion.update(at: 1) { $0.setWords(window, at: $1) }
        let settled = motion.timeline.settledTime
        let glass = motion.timeline.frame(at: settled)
        motion.isSettled = true

        window.update(Self.words(10), cutting: Fixture.fixedWidth)
        motion.update(at: settled + 1) { $0.setWords(window, at: $1) }
        #expect(!motion.isSettled)
        let moving = motion.timeline.frame(at: settled + 1.05)
        #expect(abs(moving.pill.size.width - glass.pill.size.width) < 1e-6)
        #expect(abs(moving.loft - glass.loft) < 1e-6)

        motion.isSettled = true
        motion.update(at: settled + 5) { $0.setWords(window, at: $1) }
        #expect(motion.isSettled)
    }

    @Test func springsRetargetedTogetherKeepTheirOrder() {
        var narrow = CapsuleSpring(100, omega: CapsuleTimeline.sizeOmega)
        var wide = CapsuleSpring(140, omega: CapsuleTimeline.sizeOmega)
        narrow.retarget(100, at: 0, snap: true)
        wide.retarget(140, at: 0, snap: true)
        for (time, target) in [(1.0, 200.0), (1.1, 120), (1.15, 260), (1.4, 60)] {
            narrow.retarget(target, at: time)
            wide.retarget(target + 40, at: time)
            for step in 0...60 {
                let now = time + Double(step) / 240
                #expect(narrow.value(at: now) + 40 <= wide.value(at: now) + 1e-9)
            }
        }
    }
}
