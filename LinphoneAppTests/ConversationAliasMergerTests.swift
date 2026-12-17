import XCTest
import SQLite3
@testable import LinphoneApp

final class ConversationAliasMergerTests: XCTestCase {
	private var tempDir: URL!

	override func setUpWithError() throws {
		tempDir = FileManager.default.temporaryDirectory
			.appendingPathComponent("an-merger-tests-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
	}

	override func tearDownWithError() throws {
		if let tempDir = tempDir {
			try? FileManager.default.removeItem(at: tempDir)
		}
	}

	private func loadMergeSql() throws -> String {
		let bundle = Bundle(for: CoreContext.self)
		let url = try XCTUnwrap(
			bundle.url(
				forResource: ConversationAliasMerger.sqlResourceName,
				withExtension: ConversationAliasMerger.sqlResourceExtension
			)
		)
		return try String(contentsOf: url, encoding: .utf8)
	}

	private func createFixtureDb(eventsVersion: Int64 = 65567) throws -> URL {
		let dbUrl = tempDir.appendingPathComponent("linphone.db")
		var db: OpaquePointer?
		XCTAssertEqual(sqlite3_open(dbUrl.path, &db), SQLITE_OK)
		defer { sqlite3_close(db) }

		let fixtureSql = """
		PRAGMA foreign_keys = ON;
		CREATE TABLE sip_address (id INTEGER PRIMARY KEY ASC, value VARCHAR(255) UNIQUE NOT NULL, display_name VARCHAR(255));
		CREATE TABLE content_type (id INTEGER PRIMARY KEY ASC, value VARCHAR(255) UNIQUE NOT NULL);
		CREATE TABLE event (id INTEGER PRIMARY KEY ASC, type TINYINT UNSIGNED NOT NULL, creation_time DATE NOT NULL);
		CREATE TABLE chat_room (id INTEGER PRIMARY KEY ASC, peer_sip_address_id INTEGER NOT NULL, local_sip_address_id INTEGER NOT NULL, creation_time DATE NOT NULL, last_update_time DATE NOT NULL, capabilities TINYINT UNSIGNED NOT NULL, subject VARCHAR(255), last_notify_id INT UNSIGNED DEFAULT 0, flags INT UNSIGNED DEFAULT 0, last_message_id INTEGER NOT NULL DEFAULT 0, ephemeral_enabled BOOLEAN NOT NULL DEFAULT 0, ephemeral_messages_lifetime DOUBLE NOT NULL DEFAULT 86400, muted BOOLEAN NOT NULL DEFAULT 0, conference_info_id INTEGER NOT NULL DEFAULT 0, ephemeral_messages_not_read_lifetime DOUBLE NOT NULL DEFAULT 0, UNIQUE (peer_sip_address_id, local_sip_address_id), FOREIGN KEY (peer_sip_address_id) REFERENCES sip_address(id) ON DELETE CASCADE, FOREIGN KEY (local_sip_address_id) REFERENCES sip_address(id) ON DELETE CASCADE);
		CREATE TABLE one_to_one_chat_room (chat_room_id INTEGER PRIMARY KEY ASC, participant_a_sip_address_id INTEGER NOT NULL, participant_b_sip_address_id INTEGER NOT NULL, FOREIGN KEY (chat_room_id) REFERENCES chat_room(id) ON DELETE CASCADE, FOREIGN KEY (participant_a_sip_address_id) REFERENCES sip_address(id) ON DELETE CASCADE, FOREIGN KEY (participant_b_sip_address_id) REFERENCES sip_address(id) ON DELETE CASCADE);
		CREATE TABLE chat_room_participant (id INTEGER PRIMARY KEY ASC, chat_room_id INTEGER, participant_sip_address_id INTEGER, is_admin BOOLEAN NOT NULL, UNIQUE (chat_room_id, participant_sip_address_id), FOREIGN KEY (chat_room_id) REFERENCES chat_room(id) ON DELETE CASCADE, FOREIGN KEY (participant_sip_address_id) REFERENCES sip_address(id) ON DELETE CASCADE);
		CREATE TABLE conference_event (event_id INTEGER PRIMARY KEY ASC, chat_room_id INTEGER NOT NULL, FOREIGN KEY (event_id) REFERENCES event(id) ON DELETE CASCADE, FOREIGN KEY (chat_room_id) REFERENCES chat_room(id) ON DELETE CASCADE);
		CREATE TABLE conference_chat_message_event (event_id INTEGER PRIMARY KEY ASC, from_sip_address_id INTEGER NOT NULL, to_sip_address_id INTEGER NOT NULL, time DATE, imdn_message_id VARCHAR(255) NOT NULL, state TINYINT UNSIGNED NOT NULL, direction TINYINT UNSIGNED NOT NULL, is_secured BOOLEAN NOT NULL, delivery_notification_required BOOLEAN NOT NULL DEFAULT 0, display_notification_required BOOLEAN NOT NULL DEFAULT 0, marked_as_read BOOLEAN NOT NULL DEFAULT 1, FOREIGN KEY (event_id) REFERENCES conference_event(event_id) ON DELETE CASCADE, FOREIGN KEY (from_sip_address_id) REFERENCES sip_address(id) ON DELETE CASCADE, FOREIGN KEY (to_sip_address_id) REFERENCES sip_address(id) ON DELETE CASCADE);
		CREATE TABLE conference_chat_message_reaction_event (event_id INTEGER PRIMARY KEY ASC, from_sip_address_id INTEGER NOT NULL, to_sip_address_id INTEGER NOT NULL, time DATE, body TEXT NOT NULL, imdn_message_id VARCHAR(255) NOT NULL, call_id VARCHAR(255) NOT NULL, reaction_to_message_id VARCHAR(191) NOT NULL, UNIQUE (from_sip_address_id, reaction_to_message_id), FOREIGN KEY (from_sip_address_id) REFERENCES sip_address(id) ON DELETE CASCADE, FOREIGN KEY (to_sip_address_id) REFERENCES sip_address(id) ON DELETE CASCADE);
		CREATE TABLE one_to_one_chat_room_previous_conference_id (id INTEGER PRIMARY KEY ASC, sip_address_id INTEGER NOT NULL, chat_room_id INTEGER NOT NULL, FOREIGN KEY (sip_address_id) REFERENCES sip_address(id) ON DELETE CASCADE, FOREIGN KEY (chat_room_id) REFERENCES chat_room(id) ON DELETE CASCADE);
		CREATE TABLE db_module_version (name VARCHAR(191) PRIMARY KEY, version INT UNSIGNED NOT NULL);
		INSERT INTO db_module_version VALUES ('events', \(eventsVersion)), ('friends', 65537);
		INSERT INTO content_type VALUES (1, 'text/plain');
		INSERT INTO sip_address (id, value) VALUES
			(1, 'sips:1001@pbx.example.com'),
			(2, 'sips:1002@pbx.example.com'),
			(10, 'sips:12068588757@pbx.example.com'),
			(11, 'sips:+12068588757@pbx.example.com'),
			(12, 'sip:2068588757@pbx.example.com'),
			(13, 'sip:4253338358@pbx.example.com'),
			(20, 'sips:group-conf-1@pbx.example.com');
		INSERT INTO chat_room VALUES
			(1, 10, 1, 100, 100, 3, '', 0, 0, 101, 0, 86400, 0, 0, 0),
			(2, 11, 1, 90, 200, 3, '', 0, 0, 103, 1, 3600, 1, 0, 0),
			(3, 12, 1, 50, 150, 3, '', 0, 0, 104, 0, 86400, 0, 0, 0),
			(4, 11, 2, 100, 100, 3, '', 0, 0, 105, 0, 86400, 0, 0, 0),
			(5, 13, 1, 80, 120, 3, '', 0, 0, 106, 0, 86400, 0, 0, 0),
			(6, 20, 1, 70, 130, 4, 'Team', 0, 0, 107, 0, 86400, 0, 0, 0);
		INSERT INTO one_to_one_chat_room VALUES (1, 1, 10), (2, 1, 11), (3, 1, 12), (4, 2, 11), (5, 1, 13);
		INSERT INTO chat_room_participant VALUES (1, 1, 10, 0), (2, 2, 11, 0), (3, 3, 12, 0), (4, 4, 11, 0), (5, 5, 13, 0);
		INSERT INTO event VALUES (101, 2, 100), (102, 2, 101), (103, 2, 200), (104, 2, 150), (105, 2, 100), (106, 2, 120), (107, 2, 130), (201, 20, 201);
		INSERT INTO conference_event VALUES (101, 1), (102, 2), (103, 2), (104, 3), (105, 4), (106, 5), (107, 6), (201, 2);
		INSERT INTO conference_chat_message_event VALUES
			(101, 10, 1, 100, 'm1', 5, 0, 0, 0, 0, 1),
			(102, 11, 1, 101, 'm1', 5, 0, 0, 0, 0, 0),
			(103, 11, 1, 200, 'm2', 5, 0, 0, 0, 0, 0),
			(104, 12, 1, 150, 'm3', 5, 0, 0, 0, 0, 0),
			(105, 11, 2, 100, 'm4', 5, 0, 0, 0, 0, 1),
			(106, 13, 1, 120, 'm5', 5, 0, 0, 0, 0, 0),
			(107, 20, 1, 130, 'm6', 5, 0, 0, 0, 0, 1);
		INSERT INTO conference_chat_message_reaction_event VALUES (201, 11, 1, 201, '👍', 'r1', 'c1', 'm2');
		"""
		XCTAssertEqual(sqlite3_exec(db, fixtureSql, nil, nil, nil), SQLITE_OK)
		return dbUrl
	}

	func testMergesAliasesDedupsImdnCarriesStateSeparatesAccountsAndIsIdempotent() throws {
		let dbUrl = try createFixtureDb()
		let mergeSql = try loadMergeSql()

		let result = try ConversationAliasMerger.merge(
			dbPath: dbUrl.path,
			mergeSql: mergeSql,
			preferredScheme: "sips"
		)

		XCTAssertFalse(result.skipped)
		XCTAssertEqual(result.mergedRooms, 2)
		XCTAssertEqual(result.renamedRooms, 2)
		XCTAssertEqual(result.dedupedMessages, 1)
		let backupPath = try XCTUnwrap(result.backupPath)
		XCTAssertTrue(FileManager.default.fileExists(atPath: backupPath))
		let excluded = try URL(fileURLWithPath: backupPath).resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
		XCTAssertEqual(excluded, true)
		XCTAssertEqual(
			ConversationAliasMerger.resolvePeerAlias("sip:2068588757@pbx.example.com"),
			"sips:12068588757@pbx.example.com"
		)

		ConversationAliasMerger.cleanupBackup(dbPath: dbUrl.path)
		XCTAssertFalse(FileManager.default.fileExists(atPath: backupPath))

		// Second run is a pure no-op
		let second = try ConversationAliasMerger.merge(
			dbPath: dbUrl.path,
			mergeSql: mergeSql,
			preferredScheme: "sips"
		)
		XCTAssertFalse(second.skipped)
		XCTAssertEqual(second.mergedRooms, 0)
		XCTAssertEqual(second.renamedRooms, 0)
		XCTAssertFalse(FileManager.default.fileExists(atPath: dbUrl.path + ConversationAliasMerger.backupSuffix))
	}

	func testSkipsUnknownSchemaVersionWithoutTouchingDatabase() throws {
		let dbUrl = try createFixtureDb(eventsVersion: 99999)
		let beforeBytes = try Data(contentsOf: dbUrl)
		let mergeSql = try loadMergeSql()

		let result = try ConversationAliasMerger.merge(
			dbPath: dbUrl.path,
			mergeSql: mergeSql,
			preferredScheme: "sips"
		)
		XCTAssertTrue(result.skipped)
		XCTAssertEqual(result.skipReason, "unsupported_events_version:99999")
		XCTAssertEqual(try Data(contentsOf: dbUrl), beforeBytes)
	}

	func testRollbackOnFailureLeavesDatabaseByteIdentical() throws {
		let dbUrl = try createFixtureDb()
		let beforeBytes = try Data(contentsOf: dbUrl)
		let mergeSql = try loadMergeSql()

		XCTAssertThrowsError(
			try ConversationAliasMerger.merge(
				dbPath: dbUrl.path,
				mergeSql: mergeSql,
				preferredScheme: "sips",
				injectFailureAfterSqlForTest: true
			)
		)
		XCTAssertEqual(try Data(contentsOf: dbUrl), beforeBytes)
	}
}
