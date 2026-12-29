import AppKit
import Testing
@testable import KeyboardShortcuts

@MainActor
@Test
func menuTrackingLeavesMouseMovementAndLaterKeystrokesQueued() throws {
	func key(_ code: UInt16) throws -> NSEvent {
		try #require(NSEvent.keyEvent(
			with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
			context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: code
		))
	}
	let mouse = try #require(NSEvent.mouseEvent(
		with: .mouseMoved, location: .zero, modifierFlags: [], timestamp: 0,
		windowNumber: 0, context: nil, eventNumber: 1, clickCount: 0, pressure: 0
	))
	var observed: [UInt16] = []
	var queue = try [key(1), key(2), mouse, key(3)]
	var dequeues = 0
	func handle() {
		RunLoopLocalEventMonitor.handleLeadingEvents(
			matching: .keyDown,
			next: { _, dequeue in
				guard dequeue, !queue.isEmpty else { return queue.first }
				dequeues += 1
				return queue.removeFirst()
			},
			repost: { queue.insert($0, at: 0) },
			callback: { event in
				observed.append(event.keyCode)
				return event.keyCode == 3 ? nil : event
			}
		)
	}

	handle()
	#expect(observed == [1, 2])
	#expect(dequeues == 2)
	#expect(queue.prefix(2).map(\.keyCode) == [1, 2])
	queue.removeFirst(2)
	handle()
	#expect(dequeues == 2)
	#expect(queue.removeFirst().type == .mouseMoved)
	handle()
	#expect(observed == [1, 2, 3])
	#expect(queue.isEmpty)
}
