import XCTest
import SQLite3
@testable import LinphoneApp

/// Every row of the shared phone number entry table, plus the cases around it that must keep today's behaviour.
final class PhoneNumberEntryTests: XCTestCase {

	private let one: PhoneNumberEntry.Result = .numbers(["12065551234"])

	func testPlainSpellings() {
		for typed in ["12065551234", "2065551234", "+1 (206) 555-1234", "206.555.1234", "1-206-555-1234", "206 555 1234",
					  "(206)555-1234", "+1 206 555 1234"] {
			XCTAssertEqual(PhoneNumberEntry.parse(typed), one, typed)
		}
	}

	func testFullWidthDashesAndMarks() {
		XCTAssertEqual(PhoneNumberEntry.parse("＋１ ２０６ ５５５ １２３４"), one)
		XCTAssertEqual(PhoneNumberEntry.parse("206\u{2013}555\u{2013}1234"), one)
		XCTAssertEqual(PhoneNumberEntry.parse("206\u{2212}555\u{2014}1234"), one)
		XCTAssertEqual(PhoneNumberEntry.parse("\u{200E}+1 206 555 1234\u{200F}"), one)
		XCTAssertEqual(PhoneNumberEntry.parse("206\u{00A0}555\u{202F}1234"), one)
	}

	func testWordsAroundTheNumber() {
		XCTAssertEqual(PhoneNumberEntry.parse("call me at 206-555-1234 thanks!"), one)
		XCTAssertEqual(PhoneNumberEntry.parse("Dan's cell: (206)555-1234 (mobile)"), one)
		XCTAssertEqual(PhoneNumberEntry.parse("call Dan (206) 715-5700 thx"), .numbers(["12067155700"]))
	}

	func testExtensionsAfterTheNumberAreDropped() {
		for typed in ["206-555-1234 x55", "206-555-1234 ext. 55", "206-555-1234 extension 55", "206-555-1234 #55",
					  "206-555-1234,55", "206-555-1234;55", "206-555-1234 55"] {
			XCTAssertEqual(PhoneNumberEntry.parse(typed), one, typed)
		}
	}

	func testUris() {
		for typed in ["tel:+1-206-555-1234", "tel:2065551234;ext=12", "TEL:+12065551234", "sms:+12065551234?body=hi",
					  "smsto:2065551234", "sip:+12065551234@example.com", "sips:12065551234@example.com;transport=tls",
					  "callto:2065551234", "mms://+12065551234", "tel:%2B1%20206%20555%201234", "tel:+1-206-555-1234;phone-context=example.com"] {
			XCTAssertEqual(PhoneNumberEntry.parse(typed), one, typed)
		}
	}

	func testSeveralNumbersMakeOneGroup() {
		let two: PhoneNumberEntry.Result = .numbers(["12065551234", "14255559876"])
		for typed in ["sms:+12065551234,+14255559876", "206-555-1234, 425-555-9876", "206-555-1234; 425-555-9876",
					  "206-555-1234\n425-555-9876", "206-555-1234 and 425-555-9876", "206-555-1234 or 425-555-9876",
					  "206 555 1234 425 555 9876", "smsto:2065551234,4255559876?body=hello"] {
			XCTAssertEqual(PhoneNumberEntry.parse(typed), two, typed)
		}
		XCTAssertEqual(PhoneNumberEntry.parse("206-555-1234, +1 206 555 1234"), one, "a number given twice is one member")
	}

	func testOtherDigitsNextToTheNumber() {
		XCTAssertEqual(PhoneNumberEntry.parse("12/26 206-555-1234"), one)
		XCTAssertEqual(PhoneNumberEntry.parse("Order 12 / 2065551234"), one)
	}

	func testRejects() {
		XCTAssertEqual(PhoneNumberEntry.parse("555-1234"), .reject(.missingAreaCode))
		XCTAssertEqual(PhoneNumberEntry.parse("+44 20 7946 0958"), .reject(.notNorthAmerica))
		XCTAssertEqual(PhoneNumberEntry.parse("011 44 20 7946 0958"), .reject(.notNorthAmerica))
		XCTAssertEqual(PhoneNumberEntry.parse("1-106-555-1234"), .reject(.invalidNumber))
		XCTAssertEqual(PhoneNumberEntry.parse("206-055-1234"), .reject(.invalidNumber))
		XCTAssertEqual(PhoneNumberEntry.parse("20655512"), .reject(.invalidNumber))
		XCTAssertEqual(PhoneNumberEntry.parse("tel:+442079460958"), .reject(.notNorthAmerica))
	}

	func testTodaysBehaviourKept() {
		for typed in ["12345", "101", "9998", "*9196", "3dprinters", "alice", "Dan", "1-800-FLOWERS", "sip:alice@example.com",
					  "sip:conf@206.209.87.68", "dan@206.555.1234", "", "   ", "206", "2065", "206555"] {
			XCTAssertEqual(PhoneNumberEntry.parse(typed), .unchanged, typed)
		}
	}

	func testDisplay() {
		XCTAssertEqual(PhoneNumberEntry.display("12065551234"), "(206) 555-1234")
		XCTAssertEqual(PhoneNumberEntry.display("101"), "101")
	}

	func testMessages() {
		XCTAssertEqual(PhoneNumberEntry.message(for: .missingAreaCode), "Add the area code")
		XCTAssertEqual(PhoneNumberEntry.message(for: .notNorthAmerica), "Texting reaches US and Canada numbers only")
		XCTAssertFalse(PhoneNumberEntry.message(for: .invalidNumber).hasPrefix("phone_number_entry"))
	}
}

/// Group titles made only of numbers show as (206) 209-8768, without the user's own number.
final class GroupTitleTests: XCTestCase {

	func testWebMadeSubjectWithoutOwnNumber() {
		XCTAssertEqual(GroupTitle.display(subject: "+1 206-209-8768, +1 206-739-3026, +1 425-555-9876",
										  participantUsernames: ["12067393026", "14255559876"]),
					   "(206) 739-3026, (425) 555-9876")
	}

	func testWithoutParticipantsEveryNumberIsShown() {
		XCTAssertEqual(GroupTitle.display(subject: "+1 206-209-8768, +1 206-739-3026", participantUsernames: []),
					   "(206) 209-8768, (206) 739-3026")
	}

	func testOnlyOwnNumberInSubjectShowsTheMembers() {
		XCTAssertEqual(GroupTitle.display(subject: "+1 206-209-8768", participantUsernames: ["12067393026"]),
					   "(206) 739-3026")
	}

	func testAddressSubjectShowsTheNumber() {
		XCTAssertEqual(GroupTitle.display(subject: "sips:12067155700@acceleratenetworks.sip.callpipe.com", participantUsernames: ["12067155700"]),
					   "(206) 715-5700")
		XCTAssertEqual(GroupTitle.display(subject: "sips:12067155700@acceleratenetworks.sip.callpipe.com;gr=urn:uuid:1", participantUsernames: []),
					   "(206) 715-5700")
		XCTAssertEqual(GroupTitle.display(subject: "<sip:+12067155700@host>, \"Bob\" <sip:2067393026@host>", participantUsernames: []),
					   "(206) 715-5700, (206) 739-3026")
	}

	func testAddressSubjectWithExtensionShowsUsers() {
		XCTAssertEqual(GroupTitle.display(subject: "sips:12067155700@host, sip:101@host", participantUsernames: ["101"]),
					   "(206) 715-5700, 101")
	}

	func testRealSubjectsAreKept() {
		for subject in ["Family", "Team 206", "Call 206-209-8768 later", "Office, +1 206-209-8768", "", "101, 102", "sip: talk"] {
			XCTAssertEqual(GroupTitle.display(subject: subject, participantUsernames: ["12067393026"]), subject, subject)
		}
	}
}

/// Typing, delivered and read notices are not sent where a phone (SMS/MMS) is on the other end.
final class PhoneNumberPeerTests: XCTestCase {

	func testNumbers() {
		for user in ["12065551234", "+12065551234", "2065551234"] {
			XCTAssertTrue(PhoneNumberPeer.isNumber(user), user)
		}
		for user in ["101", "9998", "alice", "12345", "1062098768", "+442079460958", "", nil] as [String?] {
			XCTAssertFalse(PhoneNumberPeer.isNumber(user), user ?? "nil")
		}
	}

	func testTypingNotices() {
		XCTAssertFalse(PhoneNumberPeer.sendsTypingNotices(isBasicOneToOne: true, peerUsername: "12065551234", memberUsernames: []))
		XCTAssertTrue(PhoneNumberPeer.sendsTypingNotices(isBasicOneToOne: true, peerUsername: "101", memberUsernames: []))
		XCTAssertFalse(PhoneNumberPeer.sendsTypingNotices(isBasicOneToOne: false, peerUsername: "conf",
														  memberUsernames: ["12065551234", "14255559876"]))
		XCTAssertTrue(PhoneNumberPeer.sendsTypingNotices(isBasicOneToOne: false, peerUsername: "conf",
														 memberUsernames: ["12065551234", "101"]))
		XCTAssertTrue(PhoneNumberPeer.sendsTypingNotices(isBasicOneToOne: false, peerUsername: "conf", memberUsernames: []))
	}

	func testReadNotices() {
		XCTAssertFalse(PhoneNumberPeer.sendsReadNotices(isBasicOneToOne: true, peerUsername: "12065551234", memberUsernames: []))
		XCTAssertTrue(PhoneNumberPeer.sendsReadNotices(isBasicOneToOne: true, peerUsername: "101", memberUsernames: []))
		// groups: none as soon as one member is a number, app users in that group included
		XCTAssertTrue(PhoneNumberPeer.sendsReadNotices(isBasicOneToOne: false, peerUsername: "conf", memberUsernames: ["101", "102"]))
		XCTAssertFalse(PhoneNumberPeer.sendsReadNotices(isBasicOneToOne: false, peerUsername: "conf",
														memberUsernames: ["101", "12068589310"]))
		XCTAssertFalse(PhoneNumberPeer.sendsReadNotices(isBasicOneToOne: false, peerUsername: "conf",
														memberUsernames: ["+14255559876", "12068589310"]))
		XCTAssertTrue(PhoneNumberPeer.sendsReadNotices(isBasicOneToOne: false, peerUsername: "conf", memberUsernames: []))
		XCTAssertTrue(PhoneNumberPeer.sendsReadNotices(isBasicOneToOne: false, peerUsername: "conf", memberUsernames: [nil, "101"]))
		// an old 1-1 room on the conference server (not basic) with a number: off too
		XCTAssertFalse(PhoneNumberPeer.sendsReadNotices(isBasicOneToOne: false, peerUsername: "chatroom-x", memberUsernames: ["12065551234"]))
	}

	func testDeliveredNotices() {
		// 1-1 as before: off to a number, on to an extension
		XCTAssertFalse(PhoneNumberPeer.sendsDeliveredNotices(isBasicOneToOne: true, peerUsername: "12065551234",
															 senderUsernames: ["12065551234"]))
		XCTAssertTrue(PhoneNumberPeer.sendsDeliveredNotices(isBasicOneToOne: true, peerUsername: "101", senderUsernames: ["101"]))
		// groups: by sender, any number in the batch turns the batch off
		XCTAssertTrue(PhoneNumberPeer.sendsDeliveredNotices(isBasicOneToOne: false, peerUsername: "conf",
															senderUsernames: ["101", "102"]))
		XCTAssertFalse(PhoneNumberPeer.sendsDeliveredNotices(isBasicOneToOne: false, peerUsername: "conf",
															 senderUsernames: ["12068589310"]))
		XCTAssertFalse(PhoneNumberPeer.sendsDeliveredNotices(isBasicOneToOne: false, peerUsername: "conf",
															 senderUsernames: ["101", "+12068589310"]))
		XCTAssertTrue(PhoneNumberPeer.sendsDeliveredNotices(isBasicOneToOne: false, peerUsername: "conf", senderUsernames: []))
		// the notification extension: none in any group, 1-1 with an extension still on
		XCTAssertFalse(PhoneNumberPeer.sendsDeliveredNotices(isBasicOneToOne: false, peerUsername: "conf",
															 senderUsernames: ["101"], groupsHeld: true))
		XCTAssertTrue(PhoneNumberPeer.sendsDeliveredNotices(isBasicOneToOne: true, peerUsername: "101",
															senderUsernames: ["101"], groupsHeld: true))
		XCTAssertFalse(PhoneNumberPeer.sendsDeliveredNotices(isBasicOneToOne: true, peerUsername: "12065551234",
															 senderUsernames: ["12065551234"], groupsHeld: true))
	}
}

/// The delivered/read notices the database owes to phone numbers are cleared before a core start; others are kept.
final class PhoneReadNoticesDatabaseTests: XCTestCase {

	func testChunksOfAtMost500() {
		XCTAssertEqual(PhoneReadNotices.chunks([]).count, 0)
		XCTAssertEqual(PhoneReadNotices.chunks([1, 2, 3]), [[1, 2, 3]])
		let ids = (1...1201).map { Int64($0) }
		let parts = PhoneReadNotices.chunks(ids)
		XCTAssertEqual(parts.map { $0.count }, [500, 500, 201])
		XCTAssertEqual(parts.flatMap { $0 }, ids)
	}

	/// More rooms and senders than one IN list holds: every chunk is cleared
	func testClearOwedManyNumbersInChunks() throws {
		let path = FileManager.default.temporaryDirectory.appendingPathComponent("notices-\(UUID().uuidString).db").path
		defer { try? FileManager.default.removeItem(atPath: path) }
		var db: OpaquePointer?
		XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
		var sql = """
		CREATE TABLE sip_address (id INTEGER PRIMARY KEY, value TEXT);
		CREATE TABLE chat_room (id INTEGER PRIMARY KEY, peer_sip_address_id INTEGER, capabilities INTEGER);
		CREATE TABLE conference_event (event_id INTEGER PRIMARY KEY, chat_room_id INTEGER);
		CREATE TABLE conference_chat_message_event (event_id INTEGER PRIMARY KEY, from_sip_address_id INTEGER,
		  direction INTEGER, delivery_notification_required INTEGER, display_notification_required INTEGER);
		INSERT INTO sip_address VALUES (1, 'sips:chatroom-g@conf.example.com');
		INSERT INTO chat_room VALUES (1, 1, 36);
		BEGIN;
		"""
		// 1,200 numbers: each has a 1-1 room (basic) with a text in it, and a text in the group
		for i in 0..<1200 {
			let addr = 10 + i
			sql += "INSERT INTO sip_address VALUES (\(addr), 'sip:1206555\(String(format: "%04d", i))@example.com');"
			sql += "INSERT INTO chat_room VALUES (\(addr), \(addr), 1);"
			sql += "INSERT INTO conference_event VALUES (\(100_000 + i), \(addr)), (\(200_000 + i), 1);"
			sql += "INSERT INTO conference_chat_message_event VALUES (\(100_000 + i), \(addr), 0, 1, 1), (\(200_000 + i), \(addr), 0, 1, 1);"
		}
		sql += "COMMIT;"
		XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
		sqlite3_close(db)

		XCTAssertEqual(PhoneReadNotices.clearOwed(dbPath: path), 2400)

		XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
		defer { sqlite3_close(db) }
		var stmt: OpaquePointer?
		XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT SUM(delivery_notification_required), SUM(display_notification_required) FROM conference_chat_message_event WHERE event_id >= 200000", -1, &stmt, nil), SQLITE_OK)
		XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
		// group texts: delivered cleared, read marks left alone
		XCTAssertEqual(sqlite3_column_int(stmt, 0), 0)
		XCTAssertEqual(sqlite3_column_int(stmt, 1), 1200)
		sqlite3_finalize(stmt)
	}

	func testUserPart() {
		XCTAssertEqual(PhoneReadNotices.userPart("sip:12065551234@example.com;transport=tls"), "12065551234")
		XCTAssertEqual(PhoneReadNotices.userPart("sips:101@example.com"), "101")
	}

	func testClearOwedKeepsExtensionsAndAppUserGroupTexts() throws {
		let path = FileManager.default.temporaryDirectory.appendingPathComponent("notices-\(UUID().uuidString).db").path
		defer { try? FileManager.default.removeItem(atPath: path) }
		var db: OpaquePointer?
		XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
		let setup = """
		CREATE TABLE sip_address (id INTEGER PRIMARY KEY, value TEXT);
		CREATE TABLE chat_room (id INTEGER PRIMARY KEY, peer_sip_address_id INTEGER, capabilities INTEGER);
		CREATE TABLE conference_event (event_id INTEGER PRIMARY KEY, chat_room_id INTEGER);
		CREATE TABLE conference_chat_message_event (event_id INTEGER PRIMARY KEY, from_sip_address_id INTEGER,
		  direction INTEGER, delivery_notification_required INTEGER, display_notification_required INTEGER);
		INSERT INTO sip_address VALUES (1, 'sip:12065551234@example.com'), (2, 'sip:101@example.com'),
		  (3, 'sip:conference-factory@example.com'), (4, 'sips:12068589310@bridge.example.com'),
		  (5, 'sips:102@example.com;gr=urn:uuid:x'), (6, 'sip:me@example.com');
		INSERT INTO chat_room VALUES (10, 1, 1), (20, 2, 1), (30, 1, 36), (40, 3, 36);
		INSERT INTO conference_event VALUES (100, 10), (101, 10), (102, 10), (200, 20), (300, 30), (400, 40),
		  (401, 40), (402, 40), (403, 40);
		INSERT INTO conference_chat_message_event VALUES
		  (100, 1, 0, 1, 1), (101, 1, 0, 0, 1), (102, 6, 1, 1, 1), (200, 2, 0, 1, 1), (300, 5, 0, 1, 1),
		  (400, 5, 0, 1, 1), (401, 4, 0, 1, 1), (402, 4, 1, 1, 1), (403, 4, 0, 0, 1);
		"""
		XCTAssertEqual(sqlite3_exec(db, setup, nil, nil, nil), SQLITE_OK)
		sqlite3_close(db)

		XCTAssertEqual(PhoneReadNotices.clearOwed(dbPath: path), 3)

		XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
		defer { sqlite3_close(db) }
		var stmt: OpaquePointer?
		XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT event_id, delivery_notification_required + display_notification_required FROM conference_chat_message_event ORDER BY event_id", -1, &stmt, nil), SQLITE_OK)
		var owed: [Int64: Int32] = [:]
		while sqlite3_step(stmt) == SQLITE_ROW { owed[sqlite3_column_int64(stmt, 0)] = sqlite3_column_int(stmt, 1) }
		sqlite3_finalize(stmt)
		// phone 1-1 incoming cleared; its outgoing and the extension untouched. Groups: the delivered mark of the
		// number's incoming text cleared (its read mark kept), app-user texts keep both for the app to send at start
		XCTAssertEqual(owed, [100: 0, 101: 0, 102: 2, 200: 2, 300: 2, 400: 2, 401: 1, 402: 2, 403: 1])
		XCTAssertEqual(PhoneReadNotices.clearOwed(dbPath: path), 0)
	}

	/// The extension leaves group texts from app users owed: they must survive any number of wakes
	func testClearOwedNeverClearsAppUserGroupTexts() throws {
		let path = FileManager.default.temporaryDirectory.appendingPathComponent("notices-\(UUID().uuidString).db").path
		defer { try? FileManager.default.removeItem(atPath: path) }
		var db: OpaquePointer?
		XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
		let setup = """
		CREATE TABLE sip_address (id INTEGER PRIMARY KEY, value TEXT);
		CREATE TABLE chat_room (id INTEGER PRIMARY KEY, peer_sip_address_id INTEGER, capabilities INTEGER);
		CREATE TABLE conference_event (event_id INTEGER PRIMARY KEY, chat_room_id INTEGER);
		CREATE TABLE conference_chat_message_event (event_id INTEGER PRIMARY KEY, from_sip_address_id INTEGER,
		  direction INTEGER, delivery_notification_required INTEGER, display_notification_required INTEGER);
		INSERT INTO sip_address VALUES (1, 'sips:chatroom-abc@conf.example.com'), (2, 'sips:101@example.com'),
		  (3, 'sips:9998@other.example.com');
		INSERT INTO chat_room VALUES (10, 1, 36);
		INSERT INTO conference_event VALUES (100, 10), (101, 10);
		INSERT INTO conference_chat_message_event VALUES (100, 2, 0, 1, 1), (101, 3, 0, 1, 1);
		"""
		XCTAssertEqual(sqlite3_exec(db, setup, nil, nil, nil), SQLITE_OK)
		sqlite3_close(db)
		for _ in 0..<3 { XCTAssertEqual(PhoneReadNotices.clearOwed(dbPath: path), 0) }
	}

	/// The other process holding the database: one busy wait at most, nothing cleared, the marks kept
	func testClearOwedGivesUpOnceWhenBusy() throws {
		let path = FileManager.default.temporaryDirectory.appendingPathComponent("notices-\(UUID().uuidString).db").path
		defer { try? FileManager.default.removeItem(atPath: path) }
		var db: OpaquePointer?
		XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
		defer { sqlite3_close(db) }
		let setup = """
		CREATE TABLE sip_address (id INTEGER PRIMARY KEY, value TEXT);
		CREATE TABLE chat_room (id INTEGER PRIMARY KEY, peer_sip_address_id INTEGER, capabilities INTEGER);
		CREATE TABLE conference_event (event_id INTEGER PRIMARY KEY, chat_room_id INTEGER);
		CREATE TABLE conference_chat_message_event (event_id INTEGER PRIMARY KEY, from_sip_address_id INTEGER,
		  direction INTEGER, delivery_notification_required INTEGER, display_notification_required INTEGER);
		INSERT INTO sip_address VALUES (1, 'sip:12065551234@example.com'), (2, 'sips:chatroom-abc@conf.example.com');
		INSERT INTO chat_room VALUES (10, 1, 1), (20, 2, 36);
		INSERT INTO conference_event VALUES (100, 10), (200, 20);
		INSERT INTO conference_chat_message_event VALUES (100, 1, 0, 1, 1), (200, 1, 0, 1, 1);
		"""
		XCTAssertEqual(sqlite3_exec(db, setup, nil, nil, nil), SQLITE_OK)
		XCTAssertEqual(sqlite3_exec(db, "BEGIN EXCLUSIVE", nil, nil, nil), SQLITE_OK)
		let start = Date()
		XCTAssertEqual(PhoneReadNotices.clearOwed(dbPath: path), 0)
		XCTAssertLessThan(Date().timeIntervalSince(start), 0.9)
		XCTAssertEqual(sqlite3_exec(db, "COMMIT", nil, nil, nil), SQLITE_OK)
		XCTAssertEqual(PhoneReadNotices.clearOwed(dbPath: path), 2)
	}
}

/// Text shared from another app: the search of New conversation, and what goes in the message field of the
/// conversation the user then picks
final class SharedTextTests: XCTestCase {

	func testNumbersAndWholeTextForTheMessage() {
		XCTAssertEqual(SharedText.compose("SHR174 text Dan (206) 715-5700 thx"),
					   .init(search: "(206) 715-5700", messageText: "SHR174 text Dan (206) 715-5700 thx"))
		XCTAssertEqual(SharedText.compose("(206) 555-1234 and 425.555.9876"),
					   .init(search: "(206) 555-1234, (425) 555-9876", messageText: "(206) 555-1234 and 425.555.9876"))
		XCTAssertEqual(SharedText.compose("  Line one\n\nline two (206) 555-1234 \n"),
					   .init(search: "(206) 555-1234", messageText: "Line one\n\nline two (206) 555-1234"))
	}

	func testBareLinksLeaveTheMessageEmpty() {
		XCTAssertEqual(SharedText.compose("tel:+1-206-555-1234"), .init(search: "(206) 555-1234", messageText: nil))
		XCTAssertEqual(SharedText.compose("sms:+12065551234"), .init(search: "(206) 555-1234", messageText: nil))
		XCTAssertEqual(SharedText.compose(" sms:+12065551234,+14255559876 "),
					   .init(search: "(206) 555-1234, (425) 555-9876", messageText: nil))
		XCTAssertEqual(SharedText.compose("sms:+12065551234?body="), .init(search: "(206) 555-1234", messageText: nil))
		// a link with words around it is text to send
		XCTAssertEqual(SharedText.compose("call tel:+12065551234").messageText, "call tel:+12065551234")
	}

	func testSmsBody() {
		XCTAssertEqual(SharedText.compose("sms:+12065551234?body=Running%20late"),
					   .init(search: "(206) 555-1234", messageText: "Running late"))
		XCTAssertEqual(SharedText.compose("sms:12065551234&body=Hi%2C%20there"),
					   .init(search: "(206) 555-1234", messageText: "Hi, there"))
		// a body that is not encoded; numbers in the body are not recipients
		XCTAssertEqual(SharedText.compose(" sms:+12065551234?body=Call 425-555-9876 now "),
					   .init(search: "(206) 555-1234", messageText: "Call 425-555-9876 now"))
		// a link inside a longer text: the whole text goes in the message field, the body is still not searched
		XCTAssertEqual(SharedText.compose("Text sms:+12065551234?body=Call%20425-555-9876 please"),
					   .init(search: "(206) 555-1234", messageText: "Text sms:+12065551234?body=Call%20425-555-9876 please"))
	}

	func testNoNumber() {
		XCTAssertEqual(SharedText.compose("lunch at noon"), .init(search: "lunch at noon", messageText: "lunch at noon"))
		XCTAssertEqual(SharedText.compose("Line one\n\nline two ").search, "Line one line two")
		XCTAssertEqual(SharedText.compose("555-1234"), .init(search: "555-1234", messageText: "555-1234"))
		XCTAssertEqual(SharedText.compose("https://example.com/page"),
					   .init(search: "https://example.com/page", messageText: "https://example.com/page"))
		XCTAssertEqual(SharedText.compose("https://example.com/item/2065551234").search, "https://example.com/item/2065551234")
		XCTAssertEqual(SharedText.compose("Shop (206) 555-1234 https://example.com/2026/12/26/4255559876"),
					   .init(search: "(206) 555-1234", messageText: "Shop (206) 555-1234 https://example.com/2026/12/26/4255559876"))
		let long = String(repeating: "a", count: 1000)
		XCTAssertEqual(SharedText.compose(long).search.count, SharedText.maxSearchLength)
		XCTAssertEqual(SharedText.compose(long).messageText, long)
		XCTAssertNil(SharedText.compose("  ").messageText)
	}
}

/// The sender in front of a group's last message in the conversation list
final class GroupSenderTests: XCTestCase {

	func testNumberIsFormatted() {
		XCTAssertEqual(GroupSender.label(contactName: nil, displayName: nil, username: "12067393026", address: "12067393026@sip.example.com"),
					   "(206) 739-3026")
		XCTAssertEqual(GroupSender.label(contactName: nil, displayName: nil, username: "+12067393026", address: "x"), "(206) 739-3026")
		XCTAssertEqual(GroupSender.label(contactName: nil, displayName: "12067393026", username: "12067393026", address: "x"),
					   "(206) 739-3026")
		XCTAssertEqual(GroupSender.label(contactName: nil, displayName: "+1 206-739-3026", username: nil, address: "x"), "(206) 739-3026")
		XCTAssertEqual(GroupSender.label(contactName: nil, displayName: nil, username: nil, address: "12067393026@sip.example.com"),
					   "(206) 739-3026")
	}

	func testNamesWin() {
		XCTAssertEqual(GroupSender.label(contactName: "Dan Ryan", displayName: "12067393026", username: "12067393026", address: "x"), "Dan Ryan")
		XCTAssertEqual(GroupSender.label(contactName: "  ", displayName: "Front Desk", username: "12067393026", address: "x"), "Front Desk")
		// a name with a number in it is a name
		XCTAssertEqual(GroupSender.label(contactName: nil, displayName: "Room 2067393026 desk", username: nil, address: "x"),
					   "Room 2067393026 desk")
	}

	func testExtensionsAndSipNamesAsTheyAre() {
		XCTAssertEqual(GroupSender.label(contactName: nil, displayName: nil, username: "101", address: "101@pbx"), "101")
		XCTAssertEqual(GroupSender.label(contactName: nil, displayName: nil, username: "alice", address: "alice@pbx"), "alice")
	}
}

final class MentionTextTests: XCTestCase {

	func testUserPart() {
		XCTAssertEqual(MentionText.userPart("sip:9998@pbx.example.com"), "9998")
		XCTAssertEqual(MentionText.userPart("sips:alice@pbx.example.com;transport=tls"), "alice")
		XCTAssertEqual(MentionText.userPart("<sip:12068589310@pbx.example.com>"), "12068589310")
		XCTAssertEqual(MentionText.userPart("sip:9998;gr=x@pbx.example.com"), "9998")
		XCTAssertEqual(MentionText.userPart("bob"), "bob")
	}

	func testInsertionFormatsPhoneNumbersOnly() {
		XCTAssertEqual(MentionText.insertion(address: "sip:12068589310@pbx.example.com"), "(206) 858-9310")
		XCTAssertEqual(MentionText.insertion(address: "sip:+12068589310@pbx.example.com"), "(206) 858-9310")
		XCTAssertEqual(MentionText.insertion(address: "sip:2068589310@pbx.example.com"), "(206) 858-9310")
		XCTAssertEqual(MentionText.insertion(address: "sip:alice@pbx.example.com"), "alice")
		XCTAssertEqual(MentionText.insertion(address: "sip:9998@pbx.example.com"), "9998")
		XCTAssertEqual(MentionText.insertion(address: "sip:+447911123456@pbx.example.com"), "+447911123456")
	}

	func testFormattedNumberMentionFound() {
		let members = ["sip:alice@pbx.example.com", "sip:12068589310@pbx.example.com", "sip:14255559876@pbx.example.com"]
		let text = "@(206) 858-9310 MEN175 see you"
		let found = MentionText.formattedNumberMention(at: text[...], addresses: members)
		XCTAssertEqual(found?.index, 1)
		XCTAssertEqual(found?.length, "@(206) 858-9310".count)
		XCTAssertEqual(MentionText.formattedNumberMention(at: "@(425) 555-9876"[...], addresses: members)?.index, 2)
	}

	func testFormattedNumberMentionNotFound() {
		let members = ["sip:12068589310@pbx.example.com", "sip:alice@pbx.example.com"]
		// another number, a longer number, plain text, an app user's mention (found word by word)
		for text in ["@(206) 858-9311 hi", "@(206) 858-93101", "(206) 858-9310", "@alice hi", "@12068589310 hi"] {
			XCTAssertNil(MentionText.formattedNumberMention(at: text[...], addresses: members), text)
		}
	}

	func testTypedSpaceAfterMentionIsNotDoubled() {
		let inserted = "Hi @(206) 858-9310 "
		XCTAssertEqual(MentionText.absorbingSpace(after: inserted, typed: inserted + " "), inserted)
		XCTAssertNil(MentionText.absorbingSpace(after: inserted, typed: inserted + "M"))
		XCTAssertNil(MentionText.absorbingSpace(after: inserted, typed: "Hi @(206) 858-9310"))
		// the message a mention plus one typed word makes, as a carrier recipient reads it
		XCTAssertEqual("@" + MentionText.insertion(address: "sip:12068589310@pbx.example.com") + " " + "MEN175",
					   "@(206) 858-9310 MEN175")
	}

	func testPickerHidesOwnAccountAndOwnExtensionOnOtherDomains() {
		let members = ["sip:12068589310@pbx.example.com", "sip:9998@pbx.example.com", "sip:9998@bridge.example.net",
					   "sip:alice@pbx.example.com", "sip:19998@pbx.example.com"]
		let shown = MentionText.pickable(members, address: { $0 }, ownAddresses: ["sip:9998@pbx.example.com"])
		XCTAssertEqual(shown, ["sip:12068589310@pbx.example.com", "sip:alice@pbx.example.com", "sip:19998@pbx.example.com"])
	}

	func testPickerKeepsEveryoneWithoutOwnAddress() {
		let members = ["sip:alice@pbx.example.com", "sip:bob@pbx.example.com"]
		XCTAssertEqual(MentionText.pickable(members, address: { $0 }, ownAddresses: []), members)
	}

	func testPickerMatchesUserPartCaseInsensitively() {
		let members = ["sip:Dan@pbx.example.com", "sip:alice@pbx.example.com"]
		XCTAssertEqual(MentionText.pickable(members, address: { $0 }, ownAddresses: ["sip:dan@other.example.com"]),
					   ["sip:alice@pbx.example.com"])
	}
}

final class ContactSectionLetterTests: XCTestCase {

	func testLettersStartSectionsOnly() {
		let names = ["alex Contact000", "Ann", "Émile", "eve", "Zoe", "", "1 Main St"]
		XCTAssertEqual(ContactsManager.sectionLetters(names: names), ["A", "", "E", "", "Z", "", "1"])
	}

	func testEmptyList() {
		XCTAssertEqual(ContactsManager.sectionLetters(names: []), [])
	}
}

final class ContactInitialsTests: XCTestCase {

	func testInitialsKeyTheCachedPicture() {
		XCTAssertEqual(ContactsManager.initials(firstName: "Alex", lastName: "Contact000"), "AC")
		XCTAssertEqual(ContactsManager.initials(firstName: "mary ann", lastName: "Lee"), "MA")
		XCTAssertEqual(ContactsManager.initials(firstName: "", lastName: "Lee"), "L")
		XCTAssertEqual(ContactsManager.initials(firstName: "", lastName: "", organization: "Acme Corp"), "A")
		XCTAssertEqual(ContactsManager.initials(firstName: "(206) 818-0879", lastName: ""), "")
	}
}

final class SharedCoreClaimTests: XCTestCase {
	func testFreshMainCoreIsTrusted() {
		XCTAssertFalse(SharedCoreClaim.isStaleMainCore(state: 1, lastUpdateMs: 100_000, nowMs: 102_500))
		XCTAssertFalse(SharedCoreClaim.isStaleMainCore(state: 1, lastUpdateMs: 100_000, nowMs: 106_000))
	}

	func testMainCoreGoneQuietIsStale() {
		// the 12-29 test: app killed 11.5 s before the text
		XCTAssertTrue(SharedCoreClaim.isStaleMainCore(state: 1, lastUpdateMs: 100_000, nowMs: 111_503))
		XCTAssertTrue(SharedCoreClaim.isStaleMainCore(state: 1, lastUpdateMs: 100_000, nowMs: 106_001))
	}

	func testNoTimeOrTimeFromBeforeABootIsStale() {
		XCTAssertTrue(SharedCoreClaim.isStaleMainCore(state: 1, lastUpdateMs: 0, nowMs: 5_000))
		XCTAssertTrue(SharedCoreClaim.isStaleMainCore(state: 1, lastUpdateMs: 900_000, nowMs: 5_000))
	}

	func testOtherStatesAreLeftToTheSdk() {
		for state in [0, 2, 3, 4] {
			XCTAssertFalse(SharedCoreClaim.isStaleMainCore(state: state, lastUpdateMs: 0, nowMs: 999_999))
		}
	}
}
