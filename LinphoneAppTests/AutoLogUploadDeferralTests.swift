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

/// Mirrors `AutoLogUploadDeferralTest.kt` on Android. A manual clock and scheduler stand in for the continuous
/// clock and the core queue.
final class AutoLogUploadDeferralTests: XCTestCase {
	private final class Timer {
		let delay: TimeInterval
		let task: () -> Void
		var cancelled = false
		init(delay: TimeInterval, task: @escaping () -> Void) {
			self.delay = delay
			self.task = task
		}
	}

	private var now: TimeInterval = 1000
	private var calls = 0
	private var timers: [Timer] = []
	private var due = 0
	private var saved: [String?] = []
	private var gate: AutoLogUploadDeferral!

	override func setUp() {
		super.setUp()
		now = 1000
		calls = 0
		timers = []
		due = 0
		saved = []
		gate = AutoLogUploadDeferral(
			clock: { [unowned self] in self.now },
			schedule: { [unowned self] delay, task in
				let timer = Timer(delay: delay, task: task)
				self.timers.append(timer)
				return { timer.cancelled = true }
			},
			callCount: { [unowned self] in self.calls }
		)
		gate.onDue = { [unowned self] in self.due += 1 }
		gate.onPendingChanged = { [unowned self] in self.saved.append($0) }
	}

	private var liveTimers: [Timer] { timers.filter { !$0.cancelled } }

	/// Moves the clock to `at` and runs the one live timer, as the core queue would.
	private func fireLiveTimer(at: TimeInterval) {
		let live = liveTimers
		XCTAssertEqual(live.count, 1, "expected exactly one armed timer")
		guard let timer = live.first else { return }
		timer.cancelled = true
		now = at
		timer.task()
	}

	// MARK: nothing going on: the daily upload is not held

	func testNothingRecentMayUploadNow() {
		XCTAssertEqual(gate.wait(), .now)
		XCTAssertFalse(gate.isPending)
		XCTAssertTrue(timers.isEmpty)
	}

	func testDailyRunsOnceTheQuietTimeIsOver() {
		gate.onWake(.coreStart)
		now += 30
		XCTAssertEqual(gate.wait(), .now)
		gate.onLastCallEnded()
		now += 31
		XCTAssertEqual(gate.wait(), .now)
	}

	// MARK: calls

	func testAnyCallHoldsAndParksWithoutATimer() {
		calls = 1
		XCTAssertEqual(gate.wait(), .forCalls)
		gate.hold("daily")
		XCTAssertTrue(gate.isPending)
		XCTAssertTrue(liveTimers.isEmpty, "nothing to time while a call exists")
		XCTAssertEqual(due, 0)
	}

	func testHeldForCallRunsSettleDelayAfterTheLastCall() {
		calls = 2
		gate.hold("on Wi-Fi now")
		calls = 1
		XCTAssertEqual(gate.wait(), .forCalls)
		calls = 0
		gate.onLastCallEnded()
		XCTAssertEqual(liveTimers.first?.delay, AutoLogUploadDeferral.callSettle)
		fireLiveTimer(at: now + 30)
		XCTAssertEqual(due, 1)
		XCTAssertEqual(gate.pendingReason, "on Wi-Fi now", "kept until the upload takes it")
	}

	func testSettleDelayAfterTheLastCall() {
		gate.onLastCallEnded()
		XCTAssertEqual(gate.wait(), .seconds(30))
		now += 29
		XCTAssertEqual(gate.wait(), .seconds(1))
		now += 1
		XCTAssertEqual(gate.wait(), .now)
	}

	func testCallEndedUploadIsTimedForTheSettleDelay() {
		gate.onLastCallEnded()
		gate.hold("call ended")
		XCTAssertEqual(liveTimers.count, 1)
		XCTAssertEqual(liveTimers.first?.delay, 30)
		fireLiveTimer(at: now + 30)
		XCTAssertEqual(due, 1)
	}

	func testCallStartingWhileWaitingParksItAgain() {
		gate.onLastCallEnded()
		gate.hold("call ended")
		calls = 1
		fireLiveTimer(at: now + 30)
		XCTAssertEqual(due, 0)
		XCTAssertTrue(liveTimers.isEmpty)
		XCTAssertEqual(gate.pendingReason, "call ended")
		calls = 0
		gate.onLastCallEnded()
		fireLiveTimer(at: now + 30)
		XCTAssertEqual(due, 1)
	}

	// MARK: wakes: push, app launch, Core start

	func testPushHolds() {
		gate.onWake(.push)
		XCTAssertEqual(gate.wait(), .seconds(30))
	}

	func testAppLaunchHolds() {
		gate.onWake(.appLaunch)
		XCTAssertEqual(gate.wait(), .seconds(30))
	}

	func testCoreStartHoldsTheDailyUploadUntilTheInviteCouldArrive() {
		// The 12-31 case: a push starts the Core, the daily upload asks before the call exists
		gate.onWake(.coreStart)
		XCTAssertEqual(gate.wait(), .seconds(30))
		gate.hold("daily")
		now += 2
		calls = 1 // the push's call
		fireLiveTimer(at: now + 28)
		XCTAssertEqual(due, 0)
		XCTAssertEqual(gate.pendingReason, "daily")
	}

	func testLaterWakeExtendsTheHold() {
		gate.onWake(.coreStart)
		gate.hold("daily")
		now += 20
		gate.onWake(.push)
		XCTAssertEqual(gate.wait(), .seconds(30))
		XCTAssertEqual(liveTimers.count, 1)
		XCTAssertEqual(liveTimers.first?.delay, 30)
		fireLiveTimer(at: now + 30)
		XCTAssertEqual(due, 1)
	}

	func testBackgroundTaskForgetsItsOwnStartButNotAPushOrACall() {
		gate.onWake(.appLaunch)
		gate.onWake(.coreStart)
		gate.forgetStartWakes()
		XCTAssertEqual(gate.wait(), .now)

		gate.onWake(.push)
		gate.forgetStartWakes()
		XCTAssertEqual(gate.wait(), .seconds(30))

		now += 30
		gate.onLastCallEnded()
		gate.forgetStartWakes()
		XCTAssertEqual(gate.wait(), .seconds(30))
	}

	// MARK: suspended app

	func testLateTimerCountsAsAWake() {
		gate.onLastCallEnded()
		gate.hold("call ended")
		// The app was suspended; the timer runs on the next resume, 52 minutes later (likely the next call's push)
		fireLiveTimer(at: now + 52 * 60)
		XCTAssertEqual(due, 0, "a late timer must not upload at once")
		XCTAssertEqual(gate.wait(), .seconds(30))
		XCTAssertEqual(liveTimers.first?.delay, 30)
		fireLiveTimer(at: now + 30)
		XCTAssertEqual(due, 1)
	}

	func testSlightlyLateTimerStillRuns() {
		gate.onLastCallEnded()
		gate.hold("call ended")
		fireLiveTimer(at: now + 30 + 4.9)
		XCTAssertEqual(due, 1)
	}

	func testParkedUploadIsTimedByTheNextWake() {
		gate.park("call ended")
		XCTAssertTrue(liveTimers.isEmpty)
		gate.onWake(.coreStart)
		fireLiveTimer(at: now + 30)
		XCTAssertEqual(due, 1)
	}

	func testRestoredReasonIsTimedByTheWakeThatFollows() {
		gate.restore("call ended")
		XCTAssertTrue(liveTimers.isEmpty)
		gate.onWake(.coreStart)
		XCTAssertEqual(liveTimers.first?.delay, 30)
		fireLiveTimer(at: now + 30)
		XCTAssertEqual(due, 1)
		XCTAssertEqual(gate.pendingReason, "call ended")
	}

	// MARK: merged reasons, never dropped

	func testReasonsAreMergedOnce() {
		gate.onLastCallEnded()
		gate.hold("call ended")
		gate.hold("daily")
		gate.hold("call ended")
		gate.hold("on Wi-Fi now")
		XCTAssertEqual(gate.pendingReason, "call ended + daily + on Wi-Fi now")
		XCTAssertEqual(liveTimers.count, 1, "one timer, one upload")
	}

	func testTakePendingClearsAndStopsTheTimer() {
		gate.onWake(.push)
		gate.hold("daily")
		gate.hold("call ended")
		XCTAssertEqual(gate.takePending(), "daily + call ended")
		XCTAssertFalse(gate.isPending)
		XCTAssertTrue(liveTimers.isEmpty)
		XCTAssertNil(gate.takePending())
		XCTAssertEqual(saved, ["daily", "daily + call ended", nil])
	}

	func testCancelledTimerDoesNotRun() {
		gate.onWake(.push)
		gate.hold("daily")
		let first = timers[0]
		now += 10
		gate.onWake(.push) // re-armed: the first timer is cancelled
		XCTAssertTrue(first.cancelled)
		first.task()
		XCTAssertEqual(due, 0)
	}

	func testMergedHelper() {
		XCTAssertEqual(AutoLogUploadDeferral.merged(nil, "daily"), "daily")
		XCTAssertEqual(AutoLogUploadDeferral.merged("daily", "daily"), "daily")
		XCTAssertEqual(AutoLogUploadDeferral.merged("call ended", "daily + call ended"), "call ended + daily")
		XCTAssertEqual(AutoLogUploadDeferral.merged("a + b", "b + c"), "a + b + c")
	}

	func testContinuousClockMovesForward() {
		let a = AutoLogUploadDeferral.continuousNow()
		let b = AutoLogUploadDeferral.continuousNow()
		XCTAssertGreaterThan(a, 0)
		XCTAssertGreaterThanOrEqual(b, a)
	}
}
