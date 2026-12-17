/*
 * Copyright (c) 2010-2026 Belledonne Communications SARL.
 *
 * This file is part of linphone-iphone
 * (see https://www.linphone.org).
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

import Foundation
import SQLite3

/// UI-free SQLite merger that consolidates split 1-to-1 Basic chat rooms sharing the same
/// canonical US/NANP peer (`1NXXNXXXXXX` across `sip:`/`sips:`, `+1`, 10-digit, 11-digit)
/// within the same local account, using the cross-platform `merge_alias_chat_rooms.sql`.
///
/// Safety guarantees:
/// - Acquires an exclusive POSIX `flock` in the shared App Group container so the main app and
///   Notification Service Extension never race on `linphone.db`.
/// - Gated on liblinphone's stored `db_module_version` (`events = 65567` for SDK 5.5.46).
/// - Takes a short-lived `VACUUM INTO` backup excluded from iCloud backup before opening the
///   transaction, and deletes it once Core enters `GlobalState.On`.
/// - Verifies message count, reaction count, `PRAGMA integrity_check`, and
///   `PRAGMA foreign_key_check` before commit; rolls back on any failure.
enum ConversationAliasMerger {
	static let supportedEventsSchemaVersion: Int64 = 65567
	static let backupSuffix = ".an-merge-backup"
	static let lockSuffix = ".an-merge.lock"
	static let sqlResourceName = "merge_alias_chat_rooms"
	static let sqlResourceExtension = "sql"

	private static let capBasic = 1
	private static let capOneToOne = 2
	private static let capConference = 4
	private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

	private static let aliasLock = NSLock()
	private static var peerAliases: [String: String] = [:]

	struct MergeResult: Equatable {
		let skipped: Bool
		let skipReason: String?
		let mergedRooms: Int
		let renamedRooms: Int
		let dedupedMessages: Int
		let backupPath: String?
		let aliasMap: [String: String]

		init(
			skipped: Bool = false,
			skipReason: String? = nil,
			mergedRooms: Int = 0,
			renamedRooms: Int = 0,
			dedupedMessages: Int = 0,
			backupPath: String? = nil,
			aliasMap: [String: String] = [:]
		) {
			self.skipped = skipped
			self.skipReason = skipReason
			self.mergedRooms = mergedRooms
			self.renamedRooms = renamedRooms
			self.dedupedMessages = dedupedMessages
			self.backupPath = backupPath
			self.aliasMap = aliasMap
		}
	}

	enum MergerError: Error, LocalizedError {
		case sqliteError(String)
		case lockUnavailable
		case invariantFailed(String)
		case injectedFailure

		var errorDescription: String? {
			switch self {
			case .sqliteError(let msg): return "SQLite error: \(msg)"
			case .lockUnavailable: return "Could not acquire App Group merge lock"
			case .invariantFailed(let msg): return "Merge invariant failed: \(msg)"
			case .injectedFailure: return "Injected failure for rollback verification"
			}
		}
	}

	static func resolvePeerAlias(_ peerUri: String) -> String {
		aliasLock.lock()
		defer { aliasLock.unlock() }
		return peerAliases[peerUri] ?? peerUri
	}

	/// Canonicalizes a `sip:` or `sips:` URI's user part via `WireNumberCanonicalizer` and
	/// normalizes its scheme to `preferredScheme` (`"sip"` or `"sips"`), stripping URI params.
	static func canonicalPeerUri(_ rawPeerUri: String, preferredScheme: String = "sip") -> String? {
		let trimmed = rawPeerUri.trimmingCharacters(in: .whitespacesAndNewlines)
			.split(separator: ";", maxSplits: 1).first.map(String.init) ?? ""
		guard let colonIdx = trimmed.firstIndex(of: ":") else { return nil }
		let scheme = trimmed[..<colonIdx].lowercased()
		guard scheme == "sip" || scheme == "sips" else { return nil }
		let rest = trimmed[trimmed.index(after: colonIdx)...]
		guard let atIdx = rest.firstIndex(of: "@"),
			  atIdx > rest.startIndex,
			  rest.index(after: atIdx) < rest.endIndex else {
			return nil
		}
		let user = String(rest[..<atIdx])
		let domain = String(rest[rest.index(after: atIdx)...]).lowercased()
		let canonicalUser = WireNumberCanonicalizer.canonicalWire(user)
		let normalizedScheme = preferredScheme.lowercased() == "sips" ? "sips" : "sip"
		return "\(normalizedScheme):\(canonicalUser)@\(domain)"
	}

	static func splitSqlStatements(_ sql: String) -> [String] {
		let cleaned = sql
			.components(separatedBy: .newlines)
			.filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("--") }
			.joined(separator: "\n")
		return cleaned
			.components(separatedBy: ";")
			.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
			.filter { !$0.isEmpty }
	}

	static func defaultDatabasePath(appGroupId: String) -> String? {
		guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupId) else {
			return nil
		}
		return container
			.appendingPathComponent("Library/Application Support/linphone/linphone.db")
			.path
	}

	static func runForIOS(dbPath: String, preferredScheme: String = "sip", bundle: Bundle = .main) throws -> MergeResult {
		guard FileManager.default.fileExists(atPath: dbPath) else {
			return MergeResult(skipped: true, skipReason: "db_missing")
		}
		guard let sqlUrl = bundle.url(forResource: sqlResourceName, withExtension: sqlResourceExtension),
			  let sql = try? String(contentsOf: sqlUrl, encoding: .utf8) else {
			return MergeResult(skipped: true, skipReason: "missing_sql_resource")
		}
		return try merge(dbPath: dbPath, mergeSql: sql, preferredScheme: preferredScheme)
	}

	static func cleanupBackup(dbPath: String) {
		let backupPath = dbPath + backupSuffix
		if FileManager.default.fileExists(atPath: backupPath) {
			try? FileManager.default.removeItem(atPath: backupPath)
		}
	}

	private struct RoomRow {
		let id: Int64
		let peerAddressId: Int64
		let peerUri: String
		let localAddressId: Int64
		let lastUpdateTime: Int64
	}

	private struct PlanEntry {
		let sourceRoomId: Int64
		let targetRoomId: Int64
		let targetPeerUri: String
		let oldPeerAddressId: Int64
		let oldPeerUri: String
		let renameInPlace: Bool
	}

	static func merge(
		dbPath: String,
		mergeSql: String,
		preferredScheme: String = "sip",
		supportedEventsVersions: Set<Int64> = [supportedEventsSchemaVersion],
		injectFailureAfterSqlForTest: Bool = false
	) throws -> MergeResult {
		guard FileManager.default.fileExists(atPath: dbPath),
			  let attrs = try? FileManager.default.attributesOfItem(atPath: dbPath),
			  let size = attrs[.size] as? NSNumber,
			  size.int64Value > 0 else {
			return MergeResult(skipped: true, skipReason: "db_missing")
		}

		// Acquire cross-process App Group flock so main app & Notification Service Extension don't race.
		let lockPath = dbPath + lockSuffix
		let lockFd = open(lockPath, O_CREAT | O_RDWR, 0o600)
		guard lockFd >= 0 else { throw MergerError.lockUnavailable }
		defer { close(lockFd) }
		guard flock(lockFd, LOCK_EX | LOCK_NB) == 0 else {
			return MergeResult(skipped: true, skipReason: "lock_busy")
		}
		defer { _ = flock(lockFd, LOCK_UN) }

		var db: OpaquePointer?
		guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let handle = db else {
			let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
			if let db = db { sqlite3_close(db) }
			throw MergerError.sqliteError(msg)
		}
		defer { sqlite3_close(handle) }

		let statements = splitSqlStatements(mergeSql)
		try exec(handle, "PRAGMA foreign_keys = ON;")

		// 1. Gate strictly on liblinphone's stored schema version.
		let hasVersionTable = try queryInt64(
			handle,
			"SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='db_module_version';"
		) ?? 0
		if hasVersionTable == 0 {
			return MergeResult(skipped: true, skipReason: "missing_db_module_version")
		}
		let eventsVersion = try queryInt64(
			handle,
			"SELECT version FROM db_module_version WHERE name = 'events';"
		)
		guard let version = eventsVersion, supportedEventsVersions.contains(version) else {
			let desc = eventsVersion.map(String.init) ?? "nil"
			return MergeResult(skipped: true, skipReason: "unsupported_events_version:\(desc)")
		}

		// 2. Scan Basic + OneToOne rooms only (never touch group/conference rooms).
		let roomSql = """
		SELECT cr.id, cr.peer_sip_address_id, pa.value, cr.local_sip_address_id, cr.last_update_time
		FROM chat_room cr
		JOIN sip_address pa ON pa.id = cr.peer_sip_address_id
		WHERE (cr.capabilities & \(capBasic | capOneToOne)) = \(capBasic | capOneToOne)
		  AND (cr.capabilities & \(capConference)) = 0;
		"""
		let rows = try queryRows(handle, roomSql).map { r in
			RoomRow(
				id: Int64(r[0] ?? "0") ?? 0,
				peerAddressId: Int64(r[1] ?? "0") ?? 0,
				peerUri: r[2] ?? "",
				localAddressId: Int64(r[3] ?? "0") ?? 0,
				lastUpdateTime: Int64(r[4] ?? "0") ?? 0
			)
		}

		var groupedKeys: [String] = []
		var grouped: [String: (localId: Int64, canonicalUri: String, rooms: [RoomRow])] = [:]
		for row in rows {
			guard let canonical = canonicalPeerUri(row.peerUri, preferredScheme: preferredScheme) else { continue }
			let key = "\(row.localAddressId)|\(canonical)"
			if grouped[key] == nil {
				groupedKeys.append(key)
				grouped[key] = (row.localAddressId, canonical, [row])
			} else {
				grouped[key]!.rooms.append(row)
			}
		}

		var plan: [PlanEntry] = []
		var newAliases: [String: String] = [:]

		for key in groupedKeys {
			let entry = grouped[key]!
			let canonicalUri = entry.canonicalUri
			let groupRooms = entry.rooms
			if let exactTarget = groupRooms.first(where: { $0.peerUri == canonicalUri }) {
				for src in groupRooms where src.id != exactTarget.id {
					plan.append(PlanEntry(
						sourceRoomId: src.id,
						targetRoomId: exactTarget.id,
						targetPeerUri: canonicalUri,
						oldPeerAddressId: src.peerAddressId,
						oldPeerUri: src.peerUri,
						renameInPlace: false
					))
					newAliases[src.peerUri] = canonicalUri
				}
			} else {
				let sorted = groupRooms.sorted {
					if $0.lastUpdateTime != $1.lastUpdateTime { return $0.lastUpdateTime > $1.lastUpdateTime }
					return $0.id < $1.id
				}
				let primary = sorted[0]
				if primary.peerUri != canonicalUri {
					plan.append(PlanEntry(
						sourceRoomId: primary.id,
						targetRoomId: primary.id,
						targetPeerUri: canonicalUri,
						oldPeerAddressId: primary.peerAddressId,
						oldPeerUri: primary.peerUri,
						renameInPlace: true
					))
					newAliases[primary.peerUri] = canonicalUri
				}
				for src in sorted.dropFirst() {
					plan.append(PlanEntry(
						sourceRoomId: src.id,
						targetRoomId: primary.id,
						targetPeerUri: canonicalUri,
						oldPeerAddressId: src.peerAddressId,
						oldPeerUri: src.peerUri,
						renameInPlace: false
					))
					newAliases[src.peerUri] = canonicalUri
				}
			}
		}

		if plan.isEmpty {
			return MergeResult(skipped: false)
		}

		// 3. Create short-lived pre-merge snapshot via VACUUM INTO and exclude it from iCloud backup.
		let backupPath = dbPath + backupSuffix
		if FileManager.default.fileExists(atPath: backupPath) {
			try? FileManager.default.removeItem(atPath: backupPath)
		}
		let escapedBackup = backupPath.replacingOccurrences(of: "'", with: "''")
		try exec(handle, "VACUUM INTO '\(escapedBackup)';")
		var backupUrl = URL(fileURLWithPath: backupPath)
		var resourceValues = URLResourceValues()
		resourceValues.isExcludedFromBackup = true
		try? backupUrl.setResourceValues(resourceValues)

		let beforeMessages = try queryInt64(handle, "SELECT COUNT(*) FROM conference_chat_message_event;") ?? 0
		let beforeReactions = try queryInt64(handle, "SELECT COUNT(*) FROM conference_chat_message_reaction_event;") ?? 0

		var inTx = false
		do {
			try exec(handle, "BEGIN IMMEDIATE;")
			inTx = true

			var targetIds: [String: Int64] = [:]
			for uri in Set(plan.map { $0.targetPeerUri }) {
				try execBindText(handle, "INSERT OR IGNORE INTO sip_address (value) VALUES (?);", uri)
				guard let id = try queryInt64BindText(handle, "SELECT id FROM sip_address WHERE value = ?;", uri) else {
					throw MergerError.invariantFailed("Failed to resolve sip_address id for \(uri)")
				}
				targetIds[uri] = id
			}

			try exec(handle, "DROP TABLE IF EXISTS temp._an_merge_plan;")
			try exec(handle, """
			CREATE TEMP TABLE _an_merge_plan (
				source_room_id INTEGER PRIMARY KEY,
				target_room_id INTEGER NOT NULL,
				target_peer_sip_address_id INTEGER NOT NULL,
				old_peer_sip_address_id INTEGER NOT NULL,
				rename_in_place INTEGER NOT NULL DEFAULT 0
			);
			""")

			for entry in plan {
				try insertPlanRow(
					handle,
					sourceRoomId: entry.sourceRoomId,
					targetRoomId: entry.targetRoomId,
					targetPeerId: targetIds[entry.targetPeerUri]!,
					oldPeerId: entry.oldPeerAddressId,
					renameInPlace: entry.renameInPlace ? 1 : 0
				)
			}

			for stmt in statements {
				try exec(handle, stmt)
			}

			if injectFailureAfterSqlForTest {
				throw MergerError.injectedFailure
			}

			let deduped = try queryInt64(handle, "SELECT COUNT(*) FROM _an_dedup_events;") ?? 0
			let afterMessages = try queryInt64(handle, "SELECT COUNT(*) FROM conference_chat_message_event;") ?? 0
			let afterReactions = try queryInt64(handle, "SELECT COUNT(*) FROM conference_chat_message_reaction_event;") ?? 0
			let integrity = try queryString(handle, "PRAGMA integrity_check;")
			let fkIssues = try queryRows(handle, "PRAGMA foreign_key_check;")

			if afterMessages != beforeMessages - deduped {
				throw MergerError.invariantFailed("Message count mismatch: after=\(afterMessages) before=\(beforeMessages) deduped=\(deduped)")
			}
			if afterReactions != beforeReactions {
				throw MergerError.invariantFailed("Reaction count mismatch: after=\(afterReactions) before=\(beforeReactions)")
			}
			if integrity != "ok" {
				throw MergerError.invariantFailed("PRAGMA integrity_check failed: \(integrity ?? "nil")")
			}
			if !fkIssues.isEmpty {
				throw MergerError.invariantFailed("PRAGMA foreign_key_check failed: \(fkIssues.count) violation(s)")
			}

			try exec(handle, "COMMIT;")
			inTx = false

			aliasLock.lock()
			for (oldUri, canonicalUri) in newAliases {
				peerAliases[oldUri] = canonicalUri
			}
			aliasLock.unlock()

			return MergeResult(
				skipped: false,
				mergedRooms: plan.filter { !$0.renameInPlace }.count,
				renamedRooms: plan.filter { $0.renameInPlace }.count,
				dedupedMessages: Int(deduped),
				backupPath: backupPath,
				aliasMap: newAliases
			)
		} catch {
			if inTx {
				_ = try? exec(handle, "ROLLBACK;")
			}
			throw error
		}
	}

	private static func exec(_ db: OpaquePointer, _ sql: String) throws {
		var errMsg: UnsafeMutablePointer<CChar>?
		let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
		if rc != SQLITE_OK {
			let msg = errMsg.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
			if let errMsg = errMsg { sqlite3_free(errMsg) }
			throw MergerError.sqliteError(msg)
		}
	}

	private static func execBindText(_ db: OpaquePointer, _ sql: String, _ text: String) throws {
		var stmt: OpaquePointer?
		guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let s = stmt else {
			throw MergerError.sqliteError(String(cString: sqlite3_errmsg(db)))
		}
		defer { sqlite3_finalize(s) }
		sqlite3_bind_text(s, 1, text, -1, sqliteTransient)
		guard sqlite3_step(s) == SQLITE_DONE else {
			throw MergerError.sqliteError(String(cString: sqlite3_errmsg(db)))
		}
	}

	private static func insertPlanRow(
		_ db: OpaquePointer,
		sourceRoomId: Int64,
		targetRoomId: Int64,
		targetPeerId: Int64,
		oldPeerId: Int64,
		renameInPlace: Int64
	) throws {
		var stmt: OpaquePointer?
		let sql = "INSERT INTO _an_merge_plan VALUES (?, ?, ?, ?, ?);"
		guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let s = stmt else {
			throw MergerError.sqliteError(String(cString: sqlite3_errmsg(db)))
		}
		defer { sqlite3_finalize(s) }
		sqlite3_bind_int64(s, 1, sourceRoomId)
		sqlite3_bind_int64(s, 2, targetRoomId)
		sqlite3_bind_int64(s, 3, targetPeerId)
		sqlite3_bind_int64(s, 4, oldPeerId)
		sqlite3_bind_int64(s, 5, renameInPlace)
		guard sqlite3_step(s) == SQLITE_DONE else {
			throw MergerError.sqliteError(String(cString: sqlite3_errmsg(db)))
		}
	}

	private static func queryInt64(_ db: OpaquePointer, _ sql: String) throws -> Int64? {
		var stmt: OpaquePointer?
		guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let s = stmt else {
			throw MergerError.sqliteError(String(cString: sqlite3_errmsg(db)))
		}
		defer { sqlite3_finalize(s) }
		guard sqlite3_step(s) == SQLITE_ROW, sqlite3_column_type(s, 0) != SQLITE_NULL else {
			return nil
		}
		return sqlite3_column_int64(s, 0)
	}

	private static func queryInt64BindText(_ db: OpaquePointer, _ sql: String, _ text: String) throws -> Int64? {
		var stmt: OpaquePointer?
		guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let s = stmt else {
			throw MergerError.sqliteError(String(cString: sqlite3_errmsg(db)))
		}
		defer { sqlite3_finalize(s) }
		sqlite3_bind_text(s, 1, text, -1, sqliteTransient)
		guard sqlite3_step(s) == SQLITE_ROW, sqlite3_column_type(s, 0) != SQLITE_NULL else {
			return nil
		}
		return sqlite3_column_int64(s, 0)
	}

	private static func queryString(_ db: OpaquePointer, _ sql: String) throws -> String? {
		var stmt: OpaquePointer?
		guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let s = stmt else {
			throw MergerError.sqliteError(String(cString: sqlite3_errmsg(db)))
		}
		defer { sqlite3_finalize(s) }
		guard sqlite3_step(s) == SQLITE_ROW, let cStr = sqlite3_column_text(s, 0) else {
			return nil
		}
		return String(cString: cStr)
	}

	private static func queryRows(_ db: OpaquePointer, _ sql: String) throws -> [[String?]] {
		var stmt: OpaquePointer?
		guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let s = stmt else {
			throw MergerError.sqliteError(String(cString: sqlite3_errmsg(db)))
		}
		defer { sqlite3_finalize(s) }
		let colCount = sqlite3_column_count(s)
		var out: [[String?]] = []
		while sqlite3_step(s) == SQLITE_ROW {
			var row: [String?] = []
			for i in 0..<colCount {
				if let cStr = sqlite3_column_text(s, i) {
					row.append(String(cString: cStr))
				} else {
					row.append(nil)
				}
			}
			out.append(row)
		}
		return out
	}
}
