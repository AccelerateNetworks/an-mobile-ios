import XCTest
import SQLite3
@testable import LinphoneApp

/// ConversationAliasMerger.repairGroupServerRooms on a database laid out like a phone's after 167/168: a 1-1
/// conversation on the group server with texts, one without, a refused group and a working one.
final class GroupServerRepairTests: XCTestCase {
	private var tempDir: URL!
	private var dbPath: String { tempDir.appendingPathComponent("linphone.db").path }

	override func setUpWithError() throws {
		tempDir = FileManager.default.temporaryDirectory
			.appendingPathComponent("an-group-repair-tests-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
		try exec("""
		PRAGMA foreign_keys = ON;
		CREATE TABLE sip_address (id INTEGER PRIMARY KEY ASC, value VARCHAR(255) UNIQUE NOT NULL, display_name VARCHAR(255));
		CREATE TABLE event (id INTEGER PRIMARY KEY ASC, type TINYINT UNSIGNED NOT NULL, creation_time DATE NOT NULL);
		CREATE TABLE chat_room (id INTEGER PRIMARY KEY ASC, peer_sip_address_id INTEGER NOT NULL, local_sip_address_id INTEGER NOT NULL, creation_time DATE NOT NULL, last_update_time DATE NOT NULL, capabilities TINYINT UNSIGNED NOT NULL, subject VARCHAR(255), last_notify_id INT UNSIGNED DEFAULT 0, flags INT UNSIGNED DEFAULT 0, last_message_id INTEGER NOT NULL DEFAULT 0, ephemeral_enabled BOOLEAN NOT NULL DEFAULT 0, ephemeral_messages_lifetime DOUBLE NOT NULL DEFAULT 86400, muted BOOLEAN NOT NULL DEFAULT 0, conference_info_id INTEGER NOT NULL DEFAULT 0, ephemeral_messages_not_read_lifetime DOUBLE NOT NULL DEFAULT 0, UNIQUE (peer_sip_address_id, local_sip_address_id), FOREIGN KEY (peer_sip_address_id) REFERENCES sip_address(id) ON DELETE CASCADE, FOREIGN KEY (local_sip_address_id) REFERENCES sip_address(id) ON DELETE CASCADE);
		CREATE TABLE chat_room_participant (id INTEGER PRIMARY KEY ASC, chat_room_id INTEGER, participant_sip_address_id INTEGER, is_admin BOOLEAN NOT NULL, UNIQUE (chat_room_id, participant_sip_address_id), FOREIGN KEY (chat_room_id) REFERENCES chat_room(id) ON DELETE CASCADE, FOREIGN KEY (participant_sip_address_id) REFERENCES sip_address(id) ON DELETE CASCADE);
		CREATE TABLE conference_event (event_id INTEGER PRIMARY KEY ASC, chat_room_id INTEGER NOT NULL, FOREIGN KEY (event_id) REFERENCES event(id) ON DELETE CASCADE, FOREIGN KEY (chat_room_id) REFERENCES chat_room(id) ON DELETE CASCADE);
		CREATE TABLE conference_chat_message_event (event_id INTEGER PRIMARY KEY ASC, from_sip_address_id INTEGER NOT NULL, to_sip_address_id INTEGER NOT NULL, time DATE, imdn_message_id VARCHAR(255) NOT NULL, state TINYINT UNSIGNED NOT NULL, direction TINYINT UNSIGNED NOT NULL, is_secured BOOLEAN NOT NULL, delivery_notification_required BOOLEAN NOT NULL DEFAULT 0, display_notification_required BOOLEAN NOT NULL DEFAULT 0, marked_as_read BOOLEAN NOT NULL DEFAULT 1, FOREIGN KEY (event_id) REFERENCES conference_event(event_id) ON DELETE CASCADE, FOREIGN KEY (from_sip_address_id) REFERENCES sip_address(id) ON DELETE CASCADE, FOREIGN KEY (to_sip_address_id) REFERENCES sip_address(id) ON DELETE CASCADE);
		CREATE TABLE chat_message_participant (event_id INTEGER, participant_sip_address_id INTEGER, state TINYINT UNSIGNED NOT NULL, state_change_time DATE NOT NULL DEFAULT '2026-09-16 23:27:30', PRIMARY KEY (event_id, participant_sip_address_id), FOREIGN KEY (event_id) REFERENCES conference_chat_message_event(event_id) ON DELETE CASCADE, FOREIGN KEY (participant_sip_address_id) REFERENCES sip_address(id) ON DELETE CASCADE);
		CREATE TABLE db_module_version (name VARCHAR(191) PRIMARY KEY, version INT UNSIGNED NOT NULL);
		INSERT INTO db_module_version VALUES ('events', \(ConversationAliasMerger.supportedEventsSchemaVersion));
		INSERT INTO sip_address (id, value) VALUES
			(1, 'sips:9998@pbx.example.com'),
			(2, 'sips:9998@pbx.example.com;gr=urn:uuid:1'),
			(3, 'sip:2067393026@pbx.example.com'),
			(4, 'sips:conference-focus@conf.example.com;conf-id=oneA~x;gr=g1'),
			(5, 'sips:conference-focus@conf.example.com;conf-id=oneB;gr=g1'),
			(6, 'sips:conference-focus@conf.example.com;conf-id=refused;gr=g1'),
			(7, 'sips:conference-focus@conf.example.com;conf-id=works;gr=g1'),
			(8, 'sip:12062098768@pbx.example.com');
		INSERT INTO chat_room (id, peer_sip_address_id, local_sip_address_id, creation_time, last_update_time, capabilities, subject, last_notify_id, last_message_id) VALUES
			(1, 4, 1, '2026-12-26 07:12:49', '2026-12-26 11:26:42', 36, 'Dummy subject', 13, 12),
			(2, 5, 1, '2026-12-26 07:16:12', '2026-12-26 07:16:12', 36, 'IMDNs', 13, 0),
			(3, 6, 1, '2026-12-26 08:25:14', '2026-12-26 08:26:08', 4, 'Boys', 0, 13),
			(4, 7, 2, '2026-12-26 07:16:08', '2026-12-26 07:24:11', 4, 'Works', 19, 0);
		INSERT INTO chat_room_participant (chat_room_id, participant_sip_address_id, is_admin) VALUES
			(1, 1, 1), (1, 3, 0), (2, 1, 1), (2, 8, 0), (3, 1, 1), (4, 1, 1);
		INSERT INTO event (id, type, creation_time) VALUES
			(10, 1, '2026-12-26 07:12:49'),
			(11, 5, '2026-12-26 11:20:00'),
			(12, 5, '2026-12-26 11:26:42'),
			(13, 5, '2026-12-26 08:26:08');
		INSERT INTO conference_event VALUES (10, 1), (11, 1), (12, 1), (13, 3);
		INSERT INTO conference_chat_message_event (event_id, from_sip_address_id, to_sip_address_id, time, imdn_message_id, state, direction, is_secured, marked_as_read) VALUES
			(11, 3, 4, '2026-12-26 11:20:00', 'in1', 6, 0, 0, 0),
			(12, 2, 4, '2026-12-26 11:26:42', 'out1', 2, 1, 0, 1),
			(13, 1, 6, '2026-12-26 08:26:08', 'out2', 3, 1, 0, 1);
		INSERT INTO chat_message_participant (event_id, participant_sip_address_id, state) VALUES (12, 3, 2);
		""")
	}

	override func tearDownWithError() throws {
		if let tempDir = tempDir {
			try? FileManager.default.removeItem(at: tempDir)
		}
	}

	func testMovesTextsToThePbxConversationAndListsRoomsToEnd() throws {
		let result = try ConversationAliasMerger.repairGroupServerRooms(dbPath: dbPath)
		XCTAssertNil(result.skipReason)
		XCTAssertEqual(result.movedMessages, 2)
		XCTAssertEqual(result.movedRooms, 1)
		XCTAssertEqual(result.createdPbxRooms, 1)
		XCTAssertEqual(Set(result.toEnd.keys), ["oneA~x", "oneB"])
		XCTAssertEqual(result.toEnd["oneA~x"]?.peer, "sips:conference-focus@conf.example.com;conf-id=oneA~x;gr=g1")

		// the PBX conversation: number in 1NXXNXXXXXX form, sip scheme, local address without gr
		let pbx = try rows("""
			SELECT c.id, c.capabilities, p.value, l.value, c.last_message_id FROM chat_room c
			JOIN sip_address p ON p.id = c.peer_sip_address_id JOIN sip_address l ON l.id = c.local_sip_address_id
			WHERE c.capabilities = 33;
			""")
		XCTAssertEqual(pbx.count, 1)
		XCTAssertEqual(pbx[0][2], "sip:12067393026@pbx.example.com")
		XCTAssertEqual(pbx[0][3], "sips:9998@pbx.example.com")
		XCTAssertEqual(pbx[0][4], "12")
		let pbxId = try XCTUnwrap(pbx[0][0])
		let texts = try rows("""
			SELECT m.imdn_message_id, m.state, m.direction, f.value, t.value, ce.chat_room_id FROM conference_chat_message_event m
			JOIN conference_event ce ON ce.event_id = m.event_id
			JOIN sip_address f ON f.id = m.from_sip_address_id JOIN sip_address t ON t.id = m.to_sip_address_id
			WHERE m.event_id IN (11, 12) ORDER BY m.event_id;
			""")
		// incoming as it was, outgoing not delivered (tap to send again)
		XCTAssertEqual(texts[0], ["in1", "6", "0", "sip:12067393026@pbx.example.com", "sips:9998@pbx.example.com", pbxId])
		XCTAssertEqual(texts[1], ["out1", "3", "1", "sips:9998@pbx.example.com", "sip:12067393026@pbx.example.com", pbxId])
		XCTAssertEqual(try rows("SELECT COUNT(*) FROM chat_message_participant;")[0][0], "0")
		// the group-server room keeps no text, the other events stay with it until the app ends it
		XCTAssertEqual(try rows("SELECT last_message_id FROM chat_room WHERE id = 1;")[0][0], "0")
		XCTAssertEqual(try rows("SELECT chat_room_id FROM conference_event WHERE event_id = 10;")[0][0], "1")

		// nothing left to move, an existing PBX conversation is reused
		let again = try ConversationAliasMerger.repairGroupServerRooms(dbPath: dbPath)
		XCTAssertEqual(again.movedMessages, 0)
		XCTAssertEqual(again.createdPbxRooms, 0)
		XCTAssertEqual(Set(again.toEnd.keys), ["oneA~x", "oneB"])
	}

	func testRemovesRoomsTheAppEndedBefore() throws {
		let result = try ConversationAliasMerger.repairGroupServerRooms(dbPath: dbPath, leftConfIds: ["oneA~x"])
		XCTAssertEqual(result.removedMovedRooms, 1)
		XCTAssertEqual(Set(result.toEnd.keys), ["oneB"])
		XCTAssertEqual(try rows("SELECT COUNT(*) FROM chat_room WHERE id = 1;")[0][0], "0")
		// its texts were moved first
		XCTAssertEqual(try rows("SELECT COUNT(*) FROM conference_chat_message_event WHERE event_id IN (11, 12);")[0][0], "2")
	}

	func testRemovesNeverConfirmedGroupsOnlyWhenAsked() throws {
		let kept = try ConversationAliasMerger.repairGroupServerRooms(dbPath: dbPath)
		XCTAssertEqual(kept.removedUnconfirmedGroups, 0)
		XCTAssertEqual(try rows("SELECT COUNT(*) FROM chat_room WHERE id = 3;")[0][0], "1")

		let removed = try ConversationAliasMerger.repairGroupServerRooms(dbPath: dbPath, removeUnconfirmedGroups: true)
		XCTAssertEqual(removed.removedUnconfirmedGroups, 1)
		XCTAssertEqual(try rows("SELECT id FROM chat_room WHERE capabilities = 4;").map { $0[0] }, ["4"])
	}

	func testKeepsANeverConfirmedGroupThatReceivedTexts() throws {
		try exec("""
			INSERT INTO event (id, type, creation_time) VALUES (14, 5, '2026-12-26 08:27:00');
			INSERT INTO conference_event VALUES (14, 3);
			INSERT INTO conference_chat_message_event (event_id, from_sip_address_id, to_sip_address_id, time, imdn_message_id, state, direction, is_secured)
				VALUES (14, 3, 1, '2026-12-26 08:27:00', 'in2', 6, 0, 0);
			""")
		let result = try ConversationAliasMerger.repairGroupServerRooms(dbPath: dbPath, removeUnconfirmedGroups: true)
		XCTAssertEqual(result.removedUnconfirmedGroups, 0)
	}

	private func exec(_ sql: String) throws {
		var db: OpaquePointer?
		XCTAssertEqual(sqlite3_open(dbPath, &db), SQLITE_OK)
		defer { sqlite3_close(db) }
		var err: UnsafeMutablePointer<CChar>?
		if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
			let msg = err.map { String(cString: $0) } ?? "?"
			sqlite3_free(err)
			XCTFail(msg)
		}
	}

	private func rows(_ sql: String) throws -> [[String?]] {
		var db: OpaquePointer?
		XCTAssertEqual(sqlite3_open(dbPath, &db), SQLITE_OK)
		defer { sqlite3_close(db) }
		var stmt: OpaquePointer?
		XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &stmt, nil), SQLITE_OK)
		defer { sqlite3_finalize(stmt) }
		var out: [[String?]] = []
		while sqlite3_step(stmt) == SQLITE_ROW {
			out.append((0..<sqlite3_column_count(stmt)).map { i in sqlite3_column_text(stmt, i).map { String(cString: $0) } })
		}
		return out
	}
}
