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

/// The lines are the SDK's own, as a phone logged them at background (only the pointers differ).
final class UnsubscribeTrackerTests: XCTestCase {

	private func queue(_ tracker: UnsubscribeTracker, dialog: String, transaction: String) {
		tracker.observe("transaction [\(transaction)]: starting transaction background task with id=[7b].")
		tracker.observe("Dialog [\(dialog)]: now updated by transaction [\(transaction)].")
		tracker.observe("belle_sip_dialog_schedule_expiration() dialog=\(dialog) expires_value=0")
	}

	private func change(_ tracker: UnsubscribeTracker, transaction: String, from: String, to: String) {
		tracker.observe("Changing [client] [SUBSCRIBE] transaction [\(transaction)], from state [\(from)] to [\(to)]")
	}

	func testAnsweredUnsubscribesSettle() {
		let tracker = UnsubscribeTracker()
		tracker.observe("Closing friend list [0x147196a08] subscriptions")
		queue(tracker, dialog: "0x147f74e00", transaction: "0x147120a80")
		change(tracker, transaction: "0x147120a80", from: "INIT", to: "TRYING")
		tracker.observe("channel [0x146850000]: message sent to [TLS://proxy.example:5061], size: [1117] bytes")
		queue(tracker, dialog: "0x147f77200", transaction: "0x146d19140")
		change(tracker, transaction: "0x146d19140", from: "INIT", to: "TRYING")
		XCTAssertEqual(tracker.counts, UnsubscribeTracker.Counts(sent: 2, listsClosed: 1))
		XCTAssertFalse(tracker.counts.settled)

		change(tracker, transaction: "0x147120a80", from: "TRYING", to: "TERMINATED")
		// the dialog is updated by the answer too, and its expiration line comes again
		tracker.observe("Dialog [0x147f74e00]: now updated by transaction [0x147120a80].")
		tracker.observe("belle_sip_dialog_schedule_expiration() dialog=0x147f74e00 expires_value=0")
		tracker.observe("Dialog [0x147f74e00] deleted (is_expired=0)")
		XCTAssertFalse(tracker.counts.settled)

		change(tracker, transaction: "0x146d19140", from: "TRYING", to: "PROCEEDING")
		change(tracker, transaction: "0x146d19140", from: "PROCEEDING", to: "COMPLETED")
		change(tracker, transaction: "0x146d19140", from: "COMPLETED", to: "TERMINATED")
		XCTAssertEqual(tracker.counts, UnsubscribeTracker.Counts(answered: 2, listsClosed: 1))
		XCTAssertTrue(tracker.counts.settled)
	}

	/// The connection's DNS lifetime has passed: the requests wait for the lookup, then leave when it ends.
	func testRequestsHeldByALookupAreWaitedFor() {
		let tracker = UnsubscribeTracker()
		tracker.observe("Closing friend list [0x148519408] subscriptions")
		queue(tracker, dialog: "0x14818be00", transaction: "0x1481fa040")
		tracker.observe("channel [0x146838000]: starting resolution of proxy.example")
		tracker.observe("channel[0x146838000]: entering state RES_IN_PROGRESS")
		tracker.observe("transaction [0x1481fa040] channel state changed to [RES_IN_PROGRESS]")
		queue(tracker, dialog: "0x1472c4e00", transaction: "0x147eec600")
		XCTAssertEqual(tracker.counts.queued, 2)
		XCTAssertFalse(tracker.counts.settled)

		tracker.observe("channel[0x146838000]: DNS resolution returned the currently used address, continue using it")
		tracker.observe("channel[0x146838000]: entering state READY")
		change(tracker, transaction: "0x1481fa040", from: "INIT", to: "TRYING")
		change(tracker, transaction: "0x147eec600", from: "INIT", to: "TRYING")
		XCTAssertEqual(tracker.counts.sent, 2)
		change(tracker, transaction: "0x1481fa040", from: "TRYING", to: "TERMINATED")
		change(tracker, transaction: "0x147eec600", from: "TRYING", to: "TERMINATED")
		XCTAssertEqual(tracker.counts.answered, 2)
		XCTAssertTrue(tracker.counts.settled)
	}

	/// What the stop did on the phone: the requests never left and were ended from INIT.
	func testRequestsEndedUnsentAreDroppedNotAnswered() {
		let tracker = UnsubscribeTracker()
		queue(tracker, dialog: "0x14818be00", transaction: "0x1481fa040")
		tracker.observe("Refresher [0x147ff0540] stopped.")
		change(tracker, transaction: "0x1481fa040", from: "INIT", to: "TERMINATED")
		tracker.observe("Dialog [0x14818be00] deleted (is_expired=0)")
		XCTAssertEqual(tracker.counts, UnsubscribeTracker.Counts(dropped: 1))
		XCTAssertTrue(tracker.counts.settled)
	}

	func testSentWithoutAnswerKeepsWaiting() {
		let tracker = UnsubscribeTracker()
		queue(tracker, dialog: "0xd1", transaction: "0xt1")
		change(tracker, transaction: "0xt1", from: "INIT", to: "TRYING")
		XCTAssertEqual(tracker.counts.sent, 1)
		XCTAssertFalse(tracker.counts.settled)
	}

	/// After a challenge the SDK sends the request again in a new transaction, outside the dialog it deleted.
	func testRetryAfterAChallengeIsFollowed() {
		let tracker = UnsubscribeTracker()
		queue(tracker, dialog: "0xd1", transaction: "0xt1")
		change(tracker, transaction: "0xt1", from: "INIT", to: "TRYING")
		change(tracker, transaction: "0xt1", from: "TRYING", to: "TERMINATED")
		change(tracker, transaction: "0xt2", from: "INIT", to: "TRYING")
		XCTAssertFalse(tracker.counts.settled)
		change(tracker, transaction: "0xt2", from: "TRYING", to: "TERMINATED")
		XCTAssertEqual(tracker.counts.answered, 2)
		XCTAssertTrue(tracker.counts.settled)
	}

	func testOtherTransactionsAreIgnored() {
		let tracker = UnsubscribeTracker()
		queue(tracker, dialog: "0xd1", transaction: "0xt1")
		tracker.observe("Changing [client] [REGISTER] transaction [0xr1], from state [INIT] to [TRYING]")
		tracker.observe("Changing [server] [NOTIFY] transaction [0xn1], from state [INIT] to [TRYING]")
		// a refresh that keeps its dialog (Expires above 0) is not an unsubscribe
		tracker.observe("Dialog [0xd2]: now updated by transaction [0xt9].")
		tracker.observe("belle_sip_dialog_schedule_expiration() dialog=0xd2 expires_value=600")
		XCTAssertEqual(tracker.counts.total, 1)
		XCTAssertEqual(tracker.counts.queued, 1)
	}

	func testBurstWithoutDialogsSettlesAtOnce() {
		let tracker = UnsubscribeTracker()
		tracker.observe("Closing friend list [0x148518408] subscriptions")
		XCTAssertTrue(tracker.counts.settled)
	}

	/// Nothing seen (the lines do not reach the app): the drain waits its whole cap, as before.
	func testNothingSeenNeverSettles() {
		let tracker = UnsubscribeTracker()
		tracker.observe("Switching LinphoneCore [0x146290000] from state LinphoneGlobalOn to LinphoneGlobalShutdown")
		XCTAssertFalse(tracker.counts.settled)

		let start = Date(timeIntervalSince1970: 1_000)
		let drain = SubscriptionDrain(started: start, seconds: 4, tracker: tracker)
		XCTAssertTrue(drain.shouldWait(now: start.addingTimeInterval(3.9)))
		XCTAssertFalse(drain.shouldWait(now: start.addingTimeInterval(4)))
	}

	func testDrainEndsWhenEveryUnsubscribeIsAnswered() {
		let tracker = UnsubscribeTracker()
		let start = Date(timeIntervalSince1970: 1_000)
		let drain = SubscriptionDrain(started: start, seconds: 4, tracker: tracker)
		queue(tracker, dialog: "0xd1", transaction: "0xt1")
		XCTAssertTrue(drain.shouldWait(now: start.addingTimeInterval(0.1)))
		change(tracker, transaction: "0xt1", from: "INIT", to: "TRYING")
		XCTAssertTrue(drain.shouldWait(now: start.addingTimeInterval(1.5)))
		change(tracker, transaction: "0xt1", from: "TRYING", to: "TERMINATED")
		XCTAssertFalse(drain.shouldWait(now: start.addingTimeInterval(1.6)))
	}

	func testConcurrentLinesAreCounted() {
		let tracker = UnsubscribeTracker()
		DispatchQueue.concurrentPerform(iterations: 200) { index in
			let dialog = "0xd\(index)"
			let transaction = "0xt\(index)"
			tracker.observe("Dialog [\(dialog)]: now updated by transaction [\(transaction)].")
			tracker.observe("belle_sip_dialog_schedule_expiration() dialog=\(dialog) expires_value=0")
			tracker.observe("Changing [client] [SUBSCRIBE] transaction [\(transaction)], from state [INIT] to [TRYING]")
			tracker.observe("Changing [client] [SUBSCRIBE] transaction [\(transaction)], from state [TRYING] to [TERMINATED]")
		}
		XCTAssertEqual(tracker.counts.answered, 200)
		XCTAssertTrue(tracker.counts.settled)
	}
}
