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

final class RecentMessageIdsTests: XCTestCase {
	private let conv = "sip:9998@sfo~sip:+12065550100@sfo"

	private func key(_ id: String, _ conversation: String? = nil) -> String {
		return RecentMessageIds.key(conversation: conversation ?? conv, messageId: id)!
	}

	func testSecondSipMessageWithTheSameIdIsARepeat() {
		var ids = RecentMessageIds()
		XCTAssertFalse(ids.isRepeat(key: key("A1B2"), owner: "call-1"))
		XCTAssertTrue(ids.isRepeat(key: key("A1B2"), owner: "call-2"))
		// the first copy stays the owner
		XCTAssertEqual(ids.owner(key("A1B2")), "call-1")
		XCTAssertEqual(ids.count, 1)
	}

	func testBothCopiesInOneBatchKeepTheFirst() {
		var ids = RecentMessageIds()
		let batch = [("id-1", "call-1"), ("id-1", "call-2")]
		let repeats = batch.map { ids.isRepeat(key: key($0.0), owner: $0.1) }
		XCTAssertEqual(repeats, [false, true])
	}

	func testTheSameMessageSeenTwiceIsNotARepeat() {
		var ids = RecentMessageIds()
		XCTAssertFalse(ids.isRepeat(key: key("id-1"), owner: "call-1"))
		XCTAssertFalse(ids.isRepeat(key: key("id-1"), owner: "call-1"))
	}

	func testDifferentIdsAreKept() {
		var ids = RecentMessageIds()
		XCTAssertFalse(ids.isRepeat(key: key("id-1"), owner: "call-1"))
		XCTAssertFalse(ids.isRepeat(key: key("id-2"), owner: "call-2"))
		XCTAssertEqual(ids.count, 2)
	}

	func testTheSameIdInAnotherConversationIsNotARepeat() {
		var ids = RecentMessageIds()
		XCTAssertFalse(ids.isRepeat(key: key("id-1"), owner: "call-1"))
		XCTAssertFalse(ids.isRepeat(key: key("id-1", "sip:9998@sfo~sip:+12065550199@sfo"), owner: "call-2"))
	}

	func testIdsAreCaseInsensitive() {
		var ids = RecentMessageIds()
		XCTAssertFalse(ids.isRepeat(key: key("ABCDEF-0123"), owner: "call-1"))
		XCTAssertTrue(ids.isRepeat(key: key("abcdef-0123"), owner: "call-2"))
	}

	func testKeyValidation() {
		XCTAssertNil(RecentMessageIds.key(conversation: "", messageId: "id"))
		XCTAssertNil(RecentMessageIds.key(conversation: conv, messageId: "  "))
		XCTAssertNil(RecentMessageIds.key(conversation: conv, messageId: "a\tb"))
		XCTAssertNil(RecentMessageIds.key(conversation: "a\nb", messageId: "id"))
		XCTAssertNil(RecentMessageIds.key(conversation: conv, messageId: String(repeating: "x", count: 513)))
		XCTAssertNotNil(RecentMessageIds.key(conversation: conv, messageId: String(repeating: "x", count: 512)))
	}

	func testCapacityDropsTheOldest() {
		var ids = RecentMessageIds(capacity: 3)
		for n in 1...4 { _ = ids.isRepeat(key: key("id-\(n)"), owner: "call-\(n)") }
		XCTAssertEqual(ids.count, 3)
		XCTAssertNil(ids.owner(key("id-1")))
		XCTAssertEqual(ids.owner(key("id-4")), "call-4")
		// the dropped id is new again
		XCTAssertFalse(ids.isRepeat(key: key("id-1"), owner: "call-9"))
	}

	func testDefaultCapacity() {
		var ids = RecentMessageIds()
		for n in 0..<600 { _ = ids.isRepeat(key: key("id-\(n)"), owner: "call-\(n)") }
		XCTAssertEqual(ids.count, RecentMessageIds.defaultCapacity)
		XCTAssertNil(ids.owner(key("id-99")))
		XCTAssertEqual(ids.owner(key("id-100")), "call-100")
	}

	func testRestartRoundTrip() {
		var ids = RecentMessageIds()
		_ = ids.isRepeat(key: key("id-1"), owner: "call-1")
		_ = ids.isRepeat(key: key("id-2"), owner: "call-2")
		var again = RecentMessageIds.parse(ids.serialize())
		XCTAssertEqual(again.count, 2)
		XCTAssertTrue(again.isRepeat(key: key("id-1"), owner: "call-3"))
		XCTAssertFalse(again.isRepeat(key: key("id-2"), owner: "call-2"))
		XCTAssertEqual(again.serialize(), ids.serialize())
	}

	func testParseSkipsBadLinesAndKeepsTheNewest() {
		let text = "only-one-field\n\(conv)\tid-1\tcall-1\n\(conv)\tid-2\t\n\(conv)\tid-3\tcall-3\textra\n\(conv)\tid-4\tcall-4\n\(conv)\tid-5\tcall-5\n"
		let ids = RecentMessageIds.parse(text, capacity: 2)
		XCTAssertEqual(ids.count, 2)
		XCTAssertNil(ids.owner(key("id-1")))
		XCTAssertNil(ids.owner(key("id-2")))
		XCTAssertNil(ids.owner(key("id-3")))
		XCTAssertEqual(ids.owner(key("id-4")), "call-4")
		XCTAssertEqual(ids.owner(key("id-5")), "call-5")
	}

	func testParseOfAnEmptyFile() {
		XCTAssertEqual(RecentMessageIds.parse("").count, 0)
	}

	func testOwnerLookupByCallId() {
		var ids = RecentMessageIds()
		_ = ids.isRepeat(key: key("id-1"), owner: "call-1")
		_ = ids.isRepeat(key: key("id-1"), owner: "call-2")
		XCTAssertTrue(ids.isOwner("call-1"))
		XCTAssertFalse(ids.isOwner("call-2"))
		XCTAssertFalse(ids.isOwner(""))
	}

	func testDroppedCallIds() {
		var dropped = DroppedCallIds(capacity: 2)
		dropped.add("call-1")
		dropped.add("call-2")
		dropped.add("call-1")
		dropped.add("call-3")
		XCTAssertEqual(dropped.callIds, ["call-1", "call-3"])
		dropped.add("")
		dropped.add("bad\nid")
		XCTAssertEqual(DroppedCallIds.parse(dropped.serialize(), capacity: 2).callIds, ["call-1", "call-3"])
		XCTAssertFalse(dropped.contains(""))
	}
}

final class InboundMessageDedupeStoreTests: XCTestCase {
	private var dir: URL!

	override func setUp() {
		super.setUp()
		dir = FileManager.default.temporaryDirectory.appendingPathComponent("an-dedupe-\(UUID().uuidString)", isDirectory: true)
	}

	override func tearDown() {
		try? FileManager.default.removeItem(at: dir)
		super.tearDown()
	}

	func testSecondCopyIsDroppedAndRemembered() {
		let store = InboundMessageDedupe(directory: dir)
		XCTAssertFalse(store.isRepeat(conversation: "c", pbxId: "id-1", callId: "call-1"))
		XCTAssertTrue(store.isRepeat(conversation: "c", pbxId: "id-1", callId: "call-2"))
		XCTAssertEqual(store.verdict(callId: "call-1"), .kept)
		XCTAssertEqual(store.verdict(callId: "call-2"), .dropped)
		XCTAssertEqual(store.verdict(callId: "call-9"), .unknown)
		XCTAssertEqual(store.verdict(callId: ""), .unknown)
	}

	func testAppAndExtensionShareTheFiles() {
		// two processes: two stores on the same files, neither overwrites what the other wrote
		let app = InboundMessageDedupe(directory: dir)
		let ext = InboundMessageDedupe(directory: dir)
		XCTAssertFalse(app.isRepeat(conversation: "c", pbxId: "id-1", callId: "call-1"))
		XCTAssertFalse(ext.isRepeat(conversation: "c", pbxId: "id-2", callId: "call-3"))
		XCTAssertTrue(ext.isRepeat(conversation: "c", pbxId: "id-1", callId: "call-2"))
		XCTAssertTrue(app.isRepeat(conversation: "c", pbxId: "id-2", callId: "call-4"))
		XCTAssertEqual(app.verdict(callId: "call-2"), .dropped)
		XCTAssertEqual(ext.verdict(callId: "call-4"), .dropped)
		XCTAssertEqual(ext.verdict(callId: "call-1"), .kept)
		XCTAssertEqual(app.verdict(callId: "call-3"), .kept)
	}

	func testRestartKeepsTheIds() {
		XCTAssertFalse(InboundMessageDedupe(directory: dir).isRepeat(conversation: "c", pbxId: "id-1", callId: "call-1"))
		XCTAssertTrue(InboundMessageDedupe(directory: dir).isRepeat(conversation: "c", pbxId: "id-1", callId: "call-2"))
	}

	func testBusyLockKeepsTheText() {
		let store = InboundMessageDedupe(directory: dir, lockTries: 2)
		XCTAssertFalse(store.isRepeat(conversation: "c", pbxId: "id-1", callId: "call-1"))
		let fd = open(dir.appendingPathComponent("an-inbound-message-ids.lock").path, O_RDWR)
		XCTAssertGreaterThanOrEqual(fd, 0)
		defer { close(fd) }
		// another open file description holds the lock, like the other process would
		XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
		XCTAssertFalse(store.isRepeat(conversation: "c", pbxId: "id-1", callId: "call-2"))
		XCTAssertEqual(store.verdict(callId: "call-2"), .unknown)
		_ = flock(fd, LOCK_UN)
		XCTAssertTrue(store.isRepeat(conversation: "c", pbxId: "id-1", callId: "call-2"))
	}

	func testWaitForVerdictReturnsAtOnceWhenKnown() {
		let store = InboundMessageDedupe(directory: dir)
		_ = store.isRepeat(conversation: "c", pbxId: "id-1", callId: "call-1")
		_ = store.isRepeat(conversation: "c", pbxId: "id-1", callId: "call-2")
		let start = Date()
		XCTAssertEqual(store.waitForVerdict(callId: "call-2", timeout: 2), .dropped)
		XCTAssertLessThan(Date().timeIntervalSince(start), 1)
		XCTAssertEqual(store.waitForVerdict(callId: "call-9", timeout: 0.1, step: 0.02), .unknown)
	}

	func testInvalidInputKeepsTheText() {
		let store = InboundMessageDedupe(directory: dir)
		XCTAssertFalse(store.isRepeat(conversation: "", pbxId: "id-1", callId: "call-1"))
		XCTAssertFalse(store.isRepeat(conversation: "c", pbxId: "id-1", callId: ""))
		XCTAssertFalse(store.isRepeat(conversation: "c", pbxId: "", callId: "call-1"))
	}
}
