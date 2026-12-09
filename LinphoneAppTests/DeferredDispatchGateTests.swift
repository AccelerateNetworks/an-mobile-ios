/*
 * Copyright (c) 2026 Accelerate Networks.
 *
 * This file is part of linphone-iphone
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program. If not, see <http://www.gnu.org/licenses/>.
 */

import XCTest
@testable import LinphoneApp

/// Tests for the gate behind CoreContext.doOnCoreQueue (#52), including the drain race fixed by #50.
/// `submit` and `start` mirror doOnCoreQueue and startDispatch, with an Int standing in for the Core
/// and a private serial queue standing in for the core queue.
final class DeferredDispatchGateTests: XCTestCase {

	private let payload = 42
	private var queue: DispatchQueue!
	private var gate: DeferredDispatchGate<Int>!
	private let recordLock = NSLock()
	private var ran: [Int] = []

	override func setUp() {
		super.setUp()
		queue = DispatchQueue(label: "DeferredDispatchGateTests.core")
		gate = DeferredDispatchGate<Int>()
		ran = []
	}

	private func record(_ id: Int) {
		recordLock.lock()
		ran.append(id)
		recordLock.unlock()
	}

	private var recorded: [Int] {
		recordLock.lock()
		defer { recordLock.unlock() }
		return ran
	}

	/// doOnCoreQueue: defer while closed, otherwise dispatch to the core queue.
	private func submit(_ action: @escaping (Int) -> Void) {
		if gate.deferIfClosed(action) { return }
		queue.async { action(self.payload) }
	}

	/// startDispatch: on the core queue, open and run the backlog inline, in order.
	private func start() {
		queue.async {
			self.gate.open().forEach { $0(self.payload) }
		}
	}

	private func drainQueue() {
		queue.sync {}
	}

	func testGateStartsClosed() {
		XCTAssertFalse(gate.isOpen)
	}

	func testDeferredActionsRunInOrderWhenOpened() {
		for id in 0..<5 {
			submit { _ in self.record(id) }
		}
		drainQueue()
		XCTAssertEqual(recorded, [], "Nothing may run while the gate is closed")

		start()
		drainQueue()
		XCTAssertEqual(recorded, [0, 1, 2, 3, 4])
	}

	func testActionsReceiveThePayload() {
		var received: Int?
		submit { received = $0 }
		start()
		drainQueue()
		XCTAssertEqual(received, payload)
	}

	func testOpenGateDispatchesDirectly() {
		XCTAssertTrue(gate.open().isEmpty)
		XCTAssertFalse(gate.deferIfClosed { _ in })
		XCTAssertTrue(gate.isOpen)
	}

	func testOpenReturnsBacklogOnlyOnce() {
		_ = gate.deferIfClosed { _ in }
		XCTAssertEqual(gate.open().count, 1)
		XCTAssertEqual(gate.open().count, 0)
	}

	func testCloseIsIdempotentAndKeepsTheBacklog() {
		_ = gate.deferIfClosed { _ in self.record(1) }
		gate.close()
		gate.close()
		gate.open().forEach { $0(payload) }
		XCTAssertEqual(recorded, [1])
	}

	func testCloseAfterOpenDefersAgain() {
		_ = gate.open()
		gate.close()
		XCTAssertFalse(gate.isOpen)
		XCTAssertTrue(gate.deferIfClosed { _ in })
	}

	func testDrainedActionMaySubmitMoreWorkWithoutDeadlock() {
		submit { _ in
			self.record(1)
			self.submit { _ in self.record(2) }
		}
		start()
		drainQueue()
		drainQueue()
		XCTAssertEqual(recorded, [1, 2])
	}

	func testBacklogRunsBeforeWorkSubmittedAfterOpening() {
		submit { _ in self.record(1) }
		start()
		submit { _ in self.record(2) }
		drainQueue()
		XCTAssertEqual(recorded, [1, 2])
	}

	/// The #50 race: actions submitted from many threads while the gate opens must each run exactly
	/// once - none stranded in a backlog nobody drains, none run twice.
	func testConcurrentSubmitsDuringOpeningAreNeverStrandedOrDuplicated() {
		let count = 2_000
		for round in 0..<20 {
			setUp()
			let opened = DispatchSemaphore(value: 0)
			DispatchQueue.global().async {
				self.start()
				opened.signal()
			}
			DispatchQueue.concurrentPerform(iterations: count) { id in
				self.submit { _ in self.record(id) }
			}
			opened.wait()
			drainQueue()

			let ids = recorded
			XCTAssertEqual(ids.count, count, "Round \(round): some actions were stranded or ran twice")
			XCTAssertEqual(Set(ids).count, count, "Round \(round): an action ran twice")
		}
	}

	/// Closing and reopening (core restart) while submissions continue must not lose work either.
	func testRestartWhileSubmittingLosesNothing() {
		let count = 1_000
		start()
		let restarts = DispatchGroup()
		DispatchQueue.global().async(group: restarts) {
			for _ in 0..<50 {
				self.queue.async { self.gate.close() }
				self.start()
			}
		}
		DispatchQueue.concurrentPerform(iterations: count) { id in
			self.submit { _ in self.record(id) }
		}
		restarts.wait()
		start() // the core ends up On
		drainQueue()
		XCTAssertEqual(Set(recorded).count, count)
		XCTAssertEqual(recorded.count, count)
	}
}
