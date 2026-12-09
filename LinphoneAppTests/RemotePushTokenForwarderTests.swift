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

/// Stands in for CoreContext. Records deliveries and holds their completions so a test decides
/// when (or whether) the "core queue" reports back.
private final class FakeTokenSink: RemotePushTokenSink {
	private(set) var delivered: [String] = []
	private var completions: [() -> Void] = []

	func deliverRemotePushToken(_ token: String, completion: @escaping () -> Void) {
		delivered.append(token)
		completions.append(completion)
	}

	/// Simulates the core queue finishing the oldest outstanding delivery.
	func completeNext() {
		guard !completions.isEmpty else { return XCTFail("No delivery to complete") }
		completions.removeFirst()()
	}
}

/// Regression tests for the push-token stash and replay (#38; behaviour from #35, #37, #42).
@MainActor
final class RemotePushTokenForwarderTests: XCTestCase {

	func testTokenBeforeAttachIsStashedThenDeliveredOnce() {
		let forwarder = RemotePushTokenForwarder()
		let sink = FakeTokenSink()

		forwarder.receive(token: "aaa")
		XCTAssertEqual(forwarder.pendingToken, "aaa")

		forwarder.attach(sink)
		XCTAssertEqual(sink.delivered, ["aaa"])

		sink.completeNext()
		XCTAssertNil(forwarder.pendingToken)
	}

	func testTokenAfterAttachIsDeliveredImmediately() {
		let forwarder = RemotePushTokenForwarder()
		let sink = FakeTokenSink()
		forwarder.attach(sink)

		forwarder.receive(token: "aaa")
		XCTAssertEqual(sink.delivered, ["aaa"])
	}

	func testDroppedDeliveryKeepsTheStash() {
		let forwarder = RemotePushTokenForwarder()
		let sink = FakeTokenSink()
		forwarder.receive(token: "aaa")
		forwarder.attach(sink)

		// Completion never comes back, e.g. the core never started and its queued action was dropped
		XCTAssertEqual(forwarder.pendingToken, "aaa")

		// A fresh context (new attach) gets it again
		let newSink = FakeTokenSink()
		forwarder.attach(newSink)
		XCTAssertEqual(newSink.delivered, ["aaa"])
	}

	func testNeverAttachedRetainsTokenAndDeliversNothing() {
		let forwarder = RemotePushTokenForwarder()
		forwarder.receive(token: "aaa")
		XCTAssertEqual(forwarder.pendingToken, "aaa")
	}

	func testNewerTokenSupersedesOlderBeforeAttach() {
		let forwarder = RemotePushTokenForwarder()
		let sink = FakeTokenSink()
		forwarder.receive(token: "aaa")
		forwarder.receive(token: "bbb")
		forwarder.attach(sink)
		XCTAssertEqual(sink.delivered, ["bbb"])
	}

	func testLateCompletionOfOlderTokenDoesNotClearNewerOne() {
		let forwarder = RemotePushTokenForwarder()
		let sink = FakeTokenSink()
		forwarder.attach(sink)

		forwarder.receive(token: "aaa")
		forwarder.receive(token: "bbb") // arrives while "aaa" is still in flight
		XCTAssertEqual(sink.delivered, ["aaa", "bbb"])

		sink.completeNext() // "aaa" reports back late
		XCTAssertEqual(forwarder.pendingToken, "bbb")

		sink.completeNext()
		XCTAssertNil(forwarder.pendingToken)
	}

	func testRepeatedAttachOfSameContextDeliversOnce() {
		let forwarder = RemotePushTokenForwarder()
		let sink = FakeTokenSink()
		forwarder.receive(token: "aaa")

		// The three .onAppear sites (and #42's launch path) may all attach the same context
		forwarder.attach(sink)
		forwarder.attach(sink)
		forwarder.attach(sink)
		XCTAssertEqual(sink.delivered, ["aaa"])

		sink.completeNext()
		forwarder.attach(sink)
		XCTAssertEqual(sink.delivered, ["aaa"])
	}

	func testSameTokenAgainWhileInFlightIsNotResent() {
		let forwarder = RemotePushTokenForwarder()
		let sink = FakeTokenSink()
		forwarder.attach(sink)
		forwarder.receive(token: "aaa")
		forwarder.receive(token: "aaa")
		XCTAssertEqual(sink.delivered, ["aaa"])
	}

	func testSameTokenAfterCompletionIsResent() {
		// APNs re-delivers the token on every launch; the core must get it each time
		let forwarder = RemotePushTokenForwarder()
		let sink = FakeTokenSink()
		forwarder.attach(sink)
		forwarder.receive(token: "aaa")
		sink.completeNext()
		forwarder.receive(token: "aaa")
		XCTAssertEqual(sink.delivered, ["aaa", "aaa"])
	}
}
