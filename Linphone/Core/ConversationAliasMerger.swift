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
import linphonesw

/// UI-free SQLite merger that consolidates split 1-to-1 Basic chat rooms sharing the same
/// canonical US/NANP peer (`1NXXNXXXXXX` across `sip:`/`sips:`, `+1`, 10-digit, 11-digit)
/// within the same local account, using the cross-platform `merge_alias_chat_rooms.sql`.
///
/// Safety guarantees:
/// - Acquires an exclusive POSIX `flock` (`LOCK_EX | LOCK_NB`) in the shared App Group container,
///   coordinated with `msgNotificationService` (`LOCK_SH`) so main app & extension never race.
/// - Gated on liblinphone's stored `db_module_version` (`events = 65567` for SDK 5.5.46).
/// - Uses SDK capability flags (`Basic | OneToOne = 33`, never `Conference`), ISO text
///   `last_update_time` sorting, and only plans phone-number alias renames or multi-room merges.
/// - Takes a short-lived `VACUUM INTO` backup excluded from iCloud backup outside the transaction,
///   builds the authoritative merge plan INSIDE `BEGIN IMMEDIATE`, verifies invariants, and
///   records exponential backoff on persistent failure.
enum ConversationAliasMerger {
	static let supportedEventsSchemaVersion: Int64 = 65567
	static let backupSuffix = ".an-merge-backup"
	static let failureMarkerSuffix = ".an-merge-failed"
	static let aliasMapSuffix = ".an-merge-aliases.json"
	static let lockSuffix = ".an-merge.lock"
	static let sqlResourceName = "merge_alias_chat_rooms"
	static let sqlResourceExtension = "sql"

	private static let baseBackoffSeconds: Int64 = 300
	private static let maxBackoffSeconds: Int64 = 86_400

	private static let capBasic = ChatRoom.Capabilities.Basic.rawValue
	private static let capOneToOne = ChatRoom.Capabilities.OneToOne.rawValue
	private static let capConference = ChatRoom.Capabilities.Conference.rawValue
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

	struct ParsedPeerUri: Equatable {
		let canonicalUri: String
		let userChanged: Bool
	}

	static func resolvePeerAlias(_ peerUri: String) -> String {
		aliasLock.lock()
		defer { aliasLock.unlock() }
		return peerAliases[peerUri] ?? peerUri
	}

	@discardableResult
	static func loadPersistedAliases(dbPath: String) -> [String: String] {
		let path = dbPath + aliasMapSuffix
		guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
			  let decoded = try? JSONDecoder().decode([String: String].self, from: data) else {
			return [:]
		}
		if !decoded.isEmpty {
			aliasLock.lock()
			for (k, v) in decoded { peerAliases[k] = v }
			aliasLock.unlock()
		}
		return decoded
	}

	static func clearInMemoryAliasesForTest() {
		aliasLock.lock()
		peerAliases.removeAll()
		aliasLock.unlock()
	}

	private static func persistAliases(dbPath: String, newAliases: [String: String]) {
		guard !newAliases.isEmpty else { return }
		var merged = loadPersistedAliases(dbPath: dbPath)
		for (k, v) in newAliases { merged[k] = v }
		let path = dbPath + aliasMapSuffix
		var url = URL(fileURLWithPath: path)
		guard let data = try? JSONEncoder().encode(merged) else { return }
		try? data.write(to: url, options: .atomic)
		var rv = URLResourceValues()
		rv.isExcludedFromBackup = true
		try? url.setResourceValues(rv)
	}

	static func parsePeerUri(_ rawPeerUri: String, preferredScheme: String = "sip") -> ParsedPeerUri? {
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
		return ParsedPeerUri(
			canonicalUri: "\(normalizedScheme):\(canonicalUser)@\(domain)",
			userChanged: canonicalUser != user
		)
	}

	/// Canonicalizes a `sip:` or `sips:` URI's user part via `WireNumberCanonicalizer` and
	/// normalizes its scheme to `preferredScheme` (`"sip"` or `"sips"`), stripping URI params.
	static func canonicalPeerUri(_ rawPeerUri: String, preferredScheme: String = "sip") -> String? {
		parsePeerUri(rawPeerUri, preferredScheme: preferredScheme)?.canonicalUri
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

	private static func isBackoffActive(dbPath: String, nowSeconds: Int64) -> Bool {
		let markerPath = dbPath + failureMarkerSuffix
		guard let raw = try? String(contentsOfFile: markerPath, encoding: .utf8) else { return false }
		let parts = raw.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":")
		guard parts.count == 2,
			  let count = Int(parts[0]), count >= 1,
			  let lastFail = Int64(parts[1]) else {
			return false
		}
		let shift = min(count - 1, 10)
		let backoff = min(maxBackoffSeconds, baseBackoffSeconds << shift)
		return nowSeconds < lastFail + backoff
	}

	private static func recordFailure(dbPath: String, nowSeconds: Int64) {
		let markerPath = dbPath + failureMarkerSuffix
		var prevCount = 0
		if let raw = try? String(contentsOfFile: markerPath, encoding: .utf8),
		   let first = raw.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":").first,
		   let parsed = Int(first) {
			prevCount = parsed
		}
		try? "\(prevCount + 1):\(nowSeconds)".write(toFile: markerPath, atomically: true, encoding: .utf8)
	}

	private static func clearFailureMarker(dbPath: String) {
		let markerPath = dbPath + failureMarkerSuffix
		if FileManager.default.fileExists(atPath: markerPath) {
			try? FileManager.default.removeItem(atPath: markerPath)
		}
	}

	private struct RoomRow {
		let id: Int64
		let peerAddressId: Int64
		let peerUri: String
		let localAddressId: Int64
		let lastUpdateTime: String
		let canonicalUri: String
		let userChanged: Bool
	}

	private struct PlanEntry {
		let sourceRoomId: Int64
		let targetRoomId: Int64
		let targetPeerUri: String
		let oldPeerAddressId: Int64
		let oldPeerUri: String
		let renameInPlace: Bool
	}

	private static func buildPlan(
		handle: OpaquePointer,
		preferredScheme: String
	) throws -> ([PlanEntry], [String: String]) {
		// Track ALL existing (local_sip_address_id, peer_uri) pairs across the entire chat_room
		// table so rename-in-place never violates UNIQUE(peer_sip_address_id, local_sip_address_id).
		var allRoomMap: [String: Int64] = [:]
		let allRows = try queryRows(handle, """
		SELECT cr.id, cr.local_sip_address_id, pa.value
		FROM chat_room cr
		JOIN sip_address pa ON pa.id = cr.peer_sip_address_id;
		""")
		for r in allRows {
			if let idStr = r[0], let id = Int64(idStr),
			   let localStr = r[1], let localId = Int64(localStr),
			   let uri = r[2] {
				allRoomMap["\(localId)|\(uri)"] = id
			}
		}

		let requiredMask = capBasic | capOneToOne
		let roomSql = """
		SELECT cr.id, cr.peer_sip_address_id, pa.value, cr.local_sip_address_id, cr.last_update_time
		FROM chat_room cr
		JOIN sip_address pa ON pa.id = cr.peer_sip_address_id
		WHERE (cr.capabilities & \(requiredMask)) = \(requiredMask)
		  AND (cr.capabilities & \(capConference)) = 0;
		"""
		let rows: [RoomRow] = try queryRows(handle, roomSql).compactMap { r in
			guard let idStr = r[0], let id = Int64(idStr),
				  let peerAddrStr = r[1], let peerAddressId = Int64(peerAddrStr),
				  let peerUri = r[2],
				  let localStr = r[3], let localAddressId = Int64(localStr),
				  let parsed = parsePeerUri(peerUri, preferredScheme: preferredScheme) else {
				return nil
			}
			return RoomRow(
				id: id,
				peerAddressId: peerAddressId,
				peerUri: peerUri,
				localAddressId: localAddressId,
				lastUpdateTime: r[4] ?? "",
				canonicalUri: parsed.canonicalUri,
				userChanged: parsed.userChanged
			)
		}

		var groupedKeys: [String] = []
		var grouped: [String: (localId: Int64, canonicalUri: String, rooms: [RoomRow])] = [:]
		for row in rows {
			let key = "\(row.localAddressId)|\(row.canonicalUri)"
			if grouped[key] == nil {
				groupedKeys.append(key)
				grouped[key] = (row.localAddressId, row.canonicalUri, [row])
			} else {
				grouped[key]!.rooms.append(row)
			}
		}

		var plan: [PlanEntry] = []
		var newAliases: [String: String] = [:]

		for key in groupedKeys {
			let entry = grouped[key]!
			let localAddressId = entry.localId
			let canonicalUri = entry.canonicalUri
			let groupRooms = entry.rooms

			// M9: Only touch rooms when the phone user part actually canonicalized OR >= 2 rooms share the group.
			if groupRooms.count == 1 && !groupRooms[0].userChanged {
				continue
			}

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
				// M8: Skip if another room outside this group already owns (local, canonicalUri).
				if let occupantId = allRoomMap["\(localAddressId)|\(canonicalUri)"],
				   !groupRooms.contains(where: { $0.id == occupantId }) {
					continue
				}

				// M2: Sort by ISO text last_update_time descending, tie-breaking by lowest id.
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

		return (plan, newAliases)
	}

	static func merge(
		dbPath: String,
		mergeSql: String,
		preferredScheme: String = "sip",
		supportedEventsVersions: Set<Int64> = [supportedEventsSchemaVersion],
		injectFailureAfterSqlForTest: Bool = false,
		nowSeconds: Int64 = Int64(Date().timeIntervalSince1970)
	) throws -> MergeResult {
		guard FileManager.default.fileExists(atPath: dbPath),
			  let attrs = try? FileManager.default.attributesOfItem(atPath: dbPath),
			  let size = attrs[.size] as? NSNumber,
			  size.int64Value > 0 else {
			return MergeResult(skipped: true, skipReason: "db_missing")
		}
		loadPersistedAliases(dbPath: dbPath)
		if isBackoffActive(dbPath: dbPath, nowSeconds: nowSeconds) {
			return MergeResult(skipped: true, skipReason: "backoff_active")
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

		// 2. Fast read-only pre-check before creating any backup file.
		let (prePlan, _) = try buildPlan(handle: handle, preferredScheme: preferredScheme)
		if prePlan.isEmpty {
			clearFailureMarker(dbPath: dbPath)
			return MergeResult(skipped: false)
		}

		// 3. Create short-lived pre-merge snapshot via VACUUM INTO OUTSIDE the transaction.
		let backupPath = dbPath + backupSuffix
		do {
			if FileManager.default.fileExists(atPath: backupPath) {
				try? FileManager.default.removeItem(atPath: backupPath)
			}
			let escapedBackup = backupPath.replacingOccurrences(of: "'", with: "''")
			try exec(handle, "VACUUM INTO '\(escapedBackup)';")
			var backupUrl = URL(fileURLWithPath: backupPath)
			var resourceValues = URLResourceValues()
			resourceValues.isExcludedFromBackup = true
			try? backupUrl.setResourceValues(resourceValues)
		} catch {
			recordFailure(dbPath: dbPath, nowSeconds: nowSeconds)
			throw error
		}

		// 4. Begin transaction BEFORE scanning authoritative plan & counts (M7).
		var inTx = false
		do {
			try exec(handle, "BEGIN IMMEDIATE;")
			inTx = true

			let (plan, newAliases) = try buildPlan(handle: handle, preferredScheme: preferredScheme)
			if plan.isEmpty {
				try exec(handle, "COMMIT;")
				inTx = false
				cleanupBackup(dbPath: dbPath)
				clearFailureMarker(dbPath: dbPath)
				return MergeResult(skipped: false)
			}

			let beforeMessages = try queryInt64(handle, "SELECT COUNT(*) FROM conference_chat_message_event;") ?? 0
			let beforeReactions = try queryInt64(handle, "SELECT COUNT(*) FROM conference_chat_message_reaction_event;") ?? 0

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

			clearFailureMarker(dbPath: dbPath)
			aliasLock.lock()
			for (oldUri, canonicalUri) in newAliases {
				peerAliases[oldUri] = canonicalUri
			}
			aliasLock.unlock()
			persistAliases(dbPath: dbPath, newAliases: newAliases)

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
			recordFailure(dbPath: dbPath, nowSeconds: nowSeconds)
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

extension ConversationAliasMerger {
	/// conf-ids of the 1-1 conversations on the group server whose texts are in the PBX conversation: the app ends
	/// them on the server and the conversation list never shows them. Set before the core starts.
	private static let toEndLock = NSLock()
	private static var _toEnd = [String: (peer: String, local: String)]()
	/// conf-id: the room's peer and local addresses as stored (the SDK leaves an empty 1-1 room out of
	/// Core.chatRooms, so the app looks it up by these)
	static var toEnd: [String: (peer: String, local: String)] {
		get { toEndLock.lock(); defer { toEndLock.unlock() }; return _toEnd }
		set { toEndLock.lock(); _toEnd = newValue; toEndLock.unlock() }
	}
	static var toEndConfIds: Set<String> { Set(toEnd.keys) }

	struct GroupServerRepair {
		var movedMessages = 0
		var movedRooms = 0
		var markedRooms = 0
		var toEnd = [String: (peer: String, local: String)]()
		var createdPbxRooms = 0
		var removedMovedRooms = 0
		var removedUnconfirmedGroups = 0
		var skipReason: String?
	}

	/// Before the core starts, in one transaction:
	/// - texts of 1-1 conversations an older version opened on the group server go to the PBX (SIP MESSAGE)
	///   conversation with the same number, created when missing, at their original times; outgoing ones become
	///   "not delivered" (they never reached anyone and can be sent again), incoming ones stay as they are;
	/// - such a conversation left over from an earlier repair (the app could not end it on the server) is removed;
	/// - groups the server never confirmed (not one NOTIFY, created over an hour ago) are removed: refused groups
	///   from before the app deleted them itself.
	/// - Parameters:
	///   - leftConfIds: conf-ids of moved conversations the app already ended on the server (the SDK keeps a room
	///     whose leave never completed); only those are removed here, the others wait for the app to end them.
	///   - removeUnconfirmedGroups: run the one-time removal of never confirmed groups.
	static func repairGroupServerRooms(dbPath: String, preferredScheme: String = "sip", leftConfIds: Set<String> = [],
									   removeUnconfirmedGroups: Bool = false,
									   supportedEventsVersions: Set<Int64> = [supportedEventsSchemaVersion]) throws -> GroupServerRepair {
		var result = GroupServerRepair()
		guard FileManager.default.fileExists(atPath: dbPath) else {
			result.skipReason = "db_missing"
			return result
		}
		let lockFd = open(dbPath + lockSuffix, O_CREAT | O_RDWR, 0o600)
		guard lockFd >= 0 else { throw MergerError.lockUnavailable }
		defer { close(lockFd) }
		guard flock(lockFd, LOCK_EX | LOCK_NB) == 0 else {
			result.skipReason = "lock_busy"
			return result
		}
		defer { _ = flock(lockFd, LOCK_UN) }
		var db: OpaquePointer?
		guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let handle = db else {
			let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
			if let db = db { sqlite3_close(db) }
			throw MergerError.sqliteError(msg)
		}
		defer { sqlite3_close(handle) }
		try exec(handle, "PRAGMA foreign_keys = ON;")
		guard (try queryInt64(handle, "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='db_module_version';") ?? 0) > 0,
			  let version = try queryInt64(handle, "SELECT version FROM db_module_version WHERE name = 'events';"),
			  supportedEventsVersions.contains(version) else {
			result.skipReason = "unsupported_events_version"
			return result
		}
		let conf = capConference, one = capOneToOne, basic = capBasic
		// ChatMessage.State.NotDelivered, ChatMessage.Direction.Outgoing, EventLog.Type.ConferenceChatMessage
		let notDelivered = 3, outgoing = 1, chatMessageType = 5

		// later starts: nothing to do costs one read, no write transaction
		let conferenceOneToOne = try queryInt64(handle, """
			SELECT COUNT(*) FROM chat_room WHERE (capabilities & \(conf)) != 0 AND (capabilities & \(one)) != 0
			AND (capabilities & \(basic)) = 0;
			""") ?? 0
		if conferenceOneToOne == 0 && !removeUnconfirmedGroups {
			return result
		}

		try exec(handle, "BEGIN IMMEDIATE;")
		do {
			if removeUnconfirmedGroups {
				// not one NOTIFY, created over an hour ago, and nothing ever came in from it
				let unconfirmed = """
					FROM chat_room c WHERE (c.capabilities & \(conf)) != 0 AND (c.capabilities & \(one)) = 0
					AND c.last_notify_id = 0 AND c.creation_time < datetime('now', '-3600 seconds')
					AND NOT EXISTS (SELECT 1 FROM conference_event ce
						JOIN conference_chat_message_event m ON m.event_id = ce.event_id
						WHERE ce.chat_room_id = c.id AND m.direction != \(outgoing))
					"""
				result.removedUnconfirmedGroups = Int(try queryInt64(handle, "SELECT COUNT(*) \(unconfirmed);") ?? 0)
				try exec(handle, "DELETE FROM chat_room WHERE id IN (SELECT c.id \(unconfirmed));")
			}

			let rooms = try queryRows(handle, """
				SELECT c.id, l.value, p.value FROM chat_room c
				JOIN sip_address l ON l.id = c.local_sip_address_id
				JOIN sip_address p ON p.id = c.peer_sip_address_id
				WHERE (c.capabilities & \(conf)) != 0 AND (c.capabilities & \(one)) != 0 AND (c.capabilities & \(basic)) = 0;
				""")
			for row in rooms {
				guard row.count == 3, let roomIdText = row[0], let roomId = Int64(roomIdText), let localValue = row[1],
					  let peerValue = row[2], let confId = confIdOf(peerValue) else { continue }
				// every one is ended on the server by the app (the bridge holds texts for it), with or without texts,
				// but only once its texts are in the PBX conversation; one the app ended before is removed here (the
				// SDK keeps a room whose leave did not complete)
				func mark() throws {
					if leftConfIds.contains(confId) {
						try exec(handle, "DELETE FROM chat_room WHERE id = \(roomId);")
						result.removedMovedRooms += 1
					} else {
						result.toEnd[confId] = (peerValue, localValue)
						result.markedRooms += 1
					}
				}
				let events = try queryRows(handle, """
					SELECT ce.event_id FROM conference_event ce JOIN event e ON e.id = ce.event_id
					WHERE ce.chat_room_id = \(roomId) AND e.type = \(chatMessageType);
					""").compactMap { $0.first ?? nil }
				guard !events.isEmpty else {
					try mark()
					continue
				}
				let local = String(localValue.prefix { $0 != ";" })
				let localUser = userPart(local)
				// the other participant: the one that is not this account
				let others = try queryRows(handle, """
					SELECT s.value FROM chat_room_participant p JOIN sip_address s ON s.id = p.participant_sip_address_id
					WHERE p.chat_room_id = \(roomId);
					""").compactMap { $0.first ?? nil }.map { String($0.prefix { $0 != ";" }) }.filter { userPart($0) != localUser }
				guard let remote = others.first else { continue }
				let peer = canonicalPeerUri(remote, preferredScheme: preferredScheme) ?? remote
				let localId = try addressId(handle, local)
				let peerId = try addressId(handle, peer)
				var target = try queryInt64(handle, """
					SELECT id FROM chat_room WHERE (capabilities & \(basic)) != 0 AND (capabilities & \(one)) != 0
					AND peer_sip_address_id = \(peerId) AND local_sip_address_id = \(localId) LIMIT 1;
					""")
				if target == nil {
					try exec(handle, """
						INSERT INTO chat_room (peer_sip_address_id, local_sip_address_id, creation_time, last_update_time, capabilities, subject, last_notify_id, flags)
						SELECT \(peerId), \(localId), creation_time, last_update_time, \(basic | one), '', 0, 0 FROM chat_room WHERE id = \(roomId);
						""")
					let created = sqlite3_last_insert_rowid(handle)
					try exec(handle, "INSERT OR IGNORE INTO chat_room_participant (chat_room_id, participant_sip_address_id, is_admin) VALUES (\(created), \(peerId), 0);")
					try exec(handle, "INSERT OR IGNORE INTO chat_room_participant (chat_room_id, participant_sip_address_id, is_admin) VALUES (\(created), \(localId), 0);")
					target = created
					result.createdPbxRooms += 1
				}
				guard let pbxRoom = target else { continue }
				let ids = events.joined(separator: ",")
				try exec(handle, """
					UPDATE conference_chat_message_event SET from_sip_address_id = \(localId), to_sip_address_id = \(peerId),
					state = \(notDelivered) WHERE event_id IN (\(ids)) AND direction = \(outgoing);
					""")
				try exec(handle, """
					UPDATE conference_chat_message_event SET from_sip_address_id = \(peerId), to_sip_address_id = \(localId)
					WHERE event_id IN (\(ids)) AND direction != \(outgoing);
					""")
				try exec(handle, "DELETE FROM chat_message_participant WHERE event_id IN (\(ids));")
				try exec(handle, "UPDATE conference_event SET chat_room_id = \(pbxRoom) WHERE event_id IN (\(ids));")
				try exec(handle, """
					UPDATE chat_room SET
					last_update_time = MAX(last_update_time, (SELECT last_update_time FROM chat_room WHERE id = \(roomId))),
					last_message_id = COALESCE((SELECT ce.event_id FROM conference_event ce JOIN event e ON e.id = ce.event_id
						WHERE ce.chat_room_id = \(pbxRoom) AND e.type = \(chatMessageType) ORDER BY e.creation_time DESC, e.id DESC LIMIT 1), last_message_id)
					WHERE id = \(pbxRoom);
					""")
				try exec(handle, "UPDATE chat_room SET last_message_id = 0 WHERE id = \(roomId);")
				try mark()
				result.movedMessages += events.count
				result.movedRooms += 1
			}
			try exec(handle, "COMMIT;")
		} catch {
			try? exec(handle, "ROLLBACK;")
			throw error
		}
		return result
	}

	/// The conf-id of a conversation on the group server, as stored. Core queue.
	static func confId(of room: ChatRoom) -> String? {
		guard let peer = room.peerAddress, peer.hasUriParam(uriParamName: "conf-id") else { return nil }
		let id = peer.getUriParam(uriParamName: "conf-id")
		return id.isEmpty ? nil : id
	}

	static func confIdOf(_ uri: String) -> String? {
		guard let range = uri.range(of: "conf-id=") else { return nil }
		let id = uri[range.upperBound...].prefix { $0 != ";" && $0 != ">" }
		return id.isEmpty ? nil : String(id)
	}

	private static func userPart(_ uri: String) -> String {
		guard let colon = uri.firstIndex(of: ":") else { return uri }
		let rest = uri[uri.index(after: colon)...]
		return String(rest.prefix { $0 != "@" })
	}

	private static func addressId(_ db: OpaquePointer, _ value: String) throws -> Int64 {
		if let id = try queryInt64BindText(db, "SELECT id FROM sip_address WHERE value = ?;", value) {
			return id
		}
		try execBindText(db, "INSERT INTO sip_address (value) VALUES (?);", value)
		return sqlite3_last_insert_rowid(db)
	}
}
