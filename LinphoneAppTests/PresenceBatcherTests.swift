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

/// A fake friend list that behaves as the SDK does on update: subscribes flagged friends that have no live
/// subscription, unsubscribes live ones without a flag, and counts the SUBSCRIBEs of each update.
private final class FakeFriend {
	let name: String
	var flag = false
	var live = false
	init(_ name: String) { self.name = name }
}

private final class FakeList {
	var enabled = false
	var ready = true
	var sentPerUpdate: [Int] = []
	var unsubscribedPerUpdate: [Int] = []
	let friends: [FakeFriend]

	init(count: Int) { friends = (0..<count).map { FakeFriend("ext\($0)") } }

	func update() {
		guard enabled else { return }
		var sub = 0, unsub = 0
		for f in friends {
			if f.flag && !f.live { f.live = true; sub += 1 }
			if !f.flag && f.live { f.live = false; unsub += 1 }
		}
		sentPerUpdate.append(sub)
		unsubscribedPerUpdate.append(unsub)
	}

	var target: PresenceBatcher<FakeFriend>.Target {
		PresenceBatcher<FakeFriend>.Target(
			getSubscriptionsEnabled: { self.enabled },
			setSubscriptionsEnabled: { self.enabled = $0; self.update() },
			isSubscribed: { $0.flag },
			setSubscribed: { $0.flag = $1 },
			update: { self.update() },
			isReady: { self.ready })
	}
}

final class PresenceBatcherTests: XCTestCase {
	private var pending: [() -> Void] = []
	private lazy var batcher = PresenceBatcher<FakeFriend>(postDelayed: { _, task in self.pending.append(task) })

	private func runAll() {
		while !pending.isEmpty { pending.removeFirst()() }
	}

	func testStartSendsTenAtATime() {
		let list = FakeList(count: 100)
		XCTAssertEqual(batcher.start(list.target, ordered: list.friends, restart: false), 100)
		runAll()
		XCTAssertTrue(list.friends.allSatisfy { $0.live })
		XCTAssertLessThanOrEqual(list.sentPerUpdate.max() ?? 0, 10)
		XCTAssertEqual(list.sentPerUpdate.reduce(0, +), 100)
	}

	func testFirstBatchGoesOutAtOnceInOrder() {
		let list = FakeList(count: 25)
		batcher.start(list.target, ordered: list.friends, restart: false)
		XCTAssertEqual(list.friends.filter { $0.live }.map { $0.name }, (0..<10).map { "ext\($0)" })
	}

	func testWaitsForRegistration() {
		let list = FakeList(count: 20)
		list.ready = false
		batcher.start(list.target, ordered: list.friends, restart: false)
		XCTAssertEqual(list.friends.filter { $0.live }.count, 0)
		pending.removeFirst()()
		XCTAssertEqual(list.friends.filter { $0.live }.count, 0)
		list.ready = true
		runAll()
		XCTAssertEqual(list.friends.filter { $0.live }.count, 20)
	}

	func testStartKeepsLiveSubscriptions() {
		let list = FakeList(count: 30)
		batcher.start(list.target, ordered: list.friends, restart: false)
		runAll()
		list.sentPerUpdate.removeAll()
		XCTAssertEqual(batcher.start(list.target, ordered: list.friends, restart: false), 0)
		runAll()
		XCTAssertEqual(list.sentPerUpdate.reduce(0, +), 0)
	}

	func testRestartReplacesTenAtATime() {
		let list = FakeList(count: 30)
		batcher.start(list.target, ordered: list.friends, restart: false)
		runAll()
		list.sentPerUpdate.removeAll()
		list.unsubscribedPerUpdate.removeAll()
		XCTAssertEqual(batcher.start(list.target, ordered: list.friends, restart: true), 30)
		runAll()
		XCTAssertEqual(list.sentPerUpdate.reduce(0, +), 30)
		XCTAssertLessThanOrEqual(list.sentPerUpdate.max() ?? 0, 10)
		XCTAssertLessThanOrEqual(list.unsubscribedPerUpdate.max() ?? 0, 10)
		XCTAssertTrue(list.friends.allSatisfy { $0.live && $0.flag })
	}

	func testConnectionLostHoldsEveryoneBackThenBatches() {
		let list = FakeList(count: 40)
		batcher.start(list.target, ordered: list.friends, restart: false)
		runAll()
		// the SDK dropped every subscription
		batcher.suspend(list.target, ordered: list.friends)
		list.friends.forEach { $0.live = false }
		XCTAssertTrue(list.friends.allSatisfy { !$0.flag })
		// registered again: an SDK update now sends nothing at once
		list.sentPerUpdate.removeAll()
		list.update()
		XCTAssertEqual(list.sentPerUpdate.last, 0)
		XCTAssertEqual(batcher.start(list.target, ordered: list.friends, restart: true), 40)
		runAll()
		XCTAssertLessThanOrEqual(list.sentPerUpdate.max() ?? 0, 10)
		XCTAssertTrue(list.friends.allSatisfy { $0.live })
	}

	func testStopUnsubscribesTenAtATimeAndListStaysOn() {
		let list = FakeList(count: 25)
		batcher.start(list.target, ordered: list.friends, restart: false)
		runAll()
		list.unsubscribedPerUpdate.removeAll()
		XCTAssertEqual(batcher.stop(list.target, ordered: list.friends), 25)
		runAll()
		XCTAssertTrue(list.enabled)
		XCTAssertTrue(list.friends.allSatisfy { !$0.live })
		XCTAssertLessThanOrEqual(list.unsubscribedPerUpdate.max() ?? 0, 10)
	}

	func testNewStartCancelsAnOldRun() {
		let list = FakeList(count: 50)
		batcher.start(list.target, ordered: list.friends, restart: false)
		batcher.stop(list.target, ordered: list.friends)
		runAll()
		XCTAssertTrue(list.friends.allSatisfy { !$0.live })
		batcher.start(list.target, ordered: list.friends, restart: false)
		runAll()
		XCTAssertTrue(list.friends.allSatisfy { $0.live })
	}

	func testReleaseGivesFlagsBack() {
		let list = FakeList(count: 15)
		list.ready = false
		batcher.start(list.target, ordered: list.friends, restart: false)
		batcher.release(list.target)
		XCTAssertTrue(list.friends.allSatisfy { $0.flag })
		XCTAssertFalse(batcher.isRunning)
	}

	func testDrainKeepsTheCoreOnForItsSecondsOnly() {
		let start = Date(timeIntervalSince1970: 1_000)
		let drain = SubscriptionDrain(started: start, seconds: 1)
		XCTAssertTrue(drain.shouldWait(now: start))
		XCTAssertTrue(drain.shouldWait(now: start.addingTimeInterval(0.99)))
		XCTAssertFalse(drain.shouldWait(now: start.addingTimeInterval(1)))
		XCTAssertFalse(drain.shouldWait(now: start.addingTimeInterval(30)))
	}

	func testDrainCapCoversADnsLookupAndStaysWithinTheBackgroundBudget() {
		// a lookup whose SRV query is never answered ends 3 s after the A answer; one round trip must fit after it
		XCTAssertGreaterThanOrEqual(CoreContext.unsubscribeWaitCapSeconds, 3.5)
		// the background task gives about 30 s, and the registration and log upload waits share it
		XCTAssertLessThanOrEqual(CoreContext.unsubscribeWaitCapSeconds, 5)
		// termination gives about 5 s in all, the core stop included
		XCTAssertLessThanOrEqual(CoreContext.terminationUnsubscribeWaitCapSeconds, 3.5)
	}
}
