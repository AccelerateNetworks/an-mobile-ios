/*
 * Copyright (c) 2010-2026 Belledonne Communications SARL.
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
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program. If not, see <http://www.gnu.org/licenses/>.
 */

import Foundation
import SQLite3
import linphonesw

/// Delivered and read notices for a text from a phone number: the PBX cannot pass them on and drops each one, after
/// a SIP round trip and a script run. In a group the SDK sends them to the sender through a 1-1 room it opens on the
/// conference server, so each one also costs a server room. The SDK only has a core-wide switch, so it is set per
/// batch of texts right before the SDK checks it and put back right after. Used by the app and the notification
/// extension.
enum PhoneReadNotices {
	/// Set while the delivered switch is off for a phone text: the value to put back if the process ended first
	static let pendingRestoreKey = "phone_notices_restore_delivered"

	/// The same for the read switch, turned off while a picture from a phone number finishes downloading
	static let pendingRestoreDisplayedKey = "phone_notices_restore_displayed"

	private static var savedDelivered: Bool?
	private static var savedDisplayed: Bool?

	/// Runs a block on the core queue after the current turn; set by the app. Core thread.
	static var onNextCoreTurn: ((@escaping () -> Void) -> Void)?

	/// Set by the notification extension: no delivered notice from it in any group, whoever sent the text. Its
	/// Contact has no gr parameter, so the conference server declines the 1-1 notice room it opens (603) and every
	/// wake leaves another empty room behind. The notices stay owed in the database and the app sends them at its
	/// next core start, through its own rooms.
	static var holdsGroupDeliveredNotices = false

	/// The core's own state at creation: puts back a switch left off by a process that ended mid-way
	static func recover(core: Core) {
		guard let config = core.config, let policy = core.imNotifPolicy else { return }
		let pending = config.getInt(section: "app", key: pendingRestoreKey, defaultValue: -1)
		if pending >= 0 {
			Log.warn("[PhoneReadNotices] Putting back the delivered notice setting left off")
			policy.sendImdnDelivered = pending == 1
			config.setInt(section: "app", key: pendingRestoreKey, value: -1)
		}
		let pendingDisplayed = config.getInt(section: "app", key: pendingRestoreDisplayedKey, defaultValue: -1)
		if pendingDisplayed >= 0 {
			Log.warn("[PhoneReadNotices] Putting back the read notice setting left off")
			policy.sendImdnDisplayed = pendingDisplayed == 1
			config.setInt(section: "app", key: pendingRestoreDisplayedKey, value: -1)
		}
		savedDelivered = nil
		savedDisplayed = nil
	}

	/// The notification extension, after recover and before the core starts: the delivered switch goes off, so the
	/// start's resend of every owed delivered notice waits for the app. Only a text from an extension in a 1-1
	/// conversation turns it back on, for its own batch (beforeDeliveredNotice). stopCore puts it back. Core thread.
	static func holdDeliveredNotices(core: Core) {
		guard let policy = core.imNotifPolicy else { return }
		if savedDelivered == nil {
			savedDelivered = policy.sendImdnDelivered
			core.config?.setInt(section: "app", key: pendingRestoreKey, value: policy.sendImdnDelivered ? 1 : 0)
		}
		policy.sendImdnDelivered = false
	}

	/// From the core's message-received callbacks, before the SDK decides on the delivered notices for this batch:
	/// off for a 1-1 text with a phone number and for a batch with a text from a phone number (in the extension, off
	/// in every group), the normal setting otherwise. Core thread.
	static func beforeDeliveredNotice(core: Core, room: ChatRoom, messages: [ChatMessage]) {
		guard let policy = core.imNotifPolicy else { return }
		let send = sendsDeliveredNotices(room, messages: messages)
		if savedDelivered == nil {
			if send { return }
			savedDelivered = policy.sendImdnDelivered
			core.config?.setInt(section: "app", key: pendingRestoreKey, value: policy.sendImdnDelivered ? 1 : 0)
		}
		policy.sendImdnDelivered = send ? (savedDelivered ?? true) : false
	}

	/// Puts the delivered switch back once the SDK sent (or skipped) the notices. Core thread, after the callbacks.
	static func afterDeliveredNotices(core: Core) {
		guard let saved = savedDelivered else { return }
		core.imNotifPolicy?.sendImdnDelivered = saved
		core.config?.setInt(section: "app", key: pendingRestoreKey, value: -1)
		savedDelivered = nil
	}

	/// Marks the conversation read, without a read notice to a phone number. Core thread.
	static func markAsRead(core: Core, room: ChatRoom) {
		guard let policy = core.imNotifPolicy else {
			room.markAsRead()
			return
		}
		// the switch may be off for a picture download until the next core turn: other conversations keep their notice
		let current = policy.sendImdnDisplayed
		let wanted = sendsReadNotices(room) ? (savedDisplayed ?? current) : false
		if wanted != current { policy.sendImdnDisplayed = wanted }
		room.markAsRead()
		if wanted != current { policy.sendImdnDisplayed = current }
	}

	/// A picture or file where notices are off: when its download ends, the SDK sends by itself, right after telling
	/// the message's listeners, a read notice if the conversation was already read and, in a group, the delivered
	/// notice. Turns those switches off at that moment, and back on at the next core turn (in the extension, at
	/// stopCore). At receipt and before a download. Core thread.
	static func watchDownload(core: Core, room: ChatRoom, message: ChatMessage) {
		guard !message.isOutgoing, message.contents.contains(where: { $0.isFileTransfer }),
			  !sendsReadNotices(room) || !sendsDeliveredNotices(room, messages: [message]) else { return }
		message.addDelegate(delegate: downloadWatcher)
	}

	private static let downloadWatcher = ChatMessageDelegateStub(onMsgStateChanged: { (message: ChatMessage, state: ChatMessage.State) in
		guard state == .FileTransferDone, let core = message.core, let policy = core.imNotifPolicy,
			  let room = message.chatRoom else { return }
		if !sendsReadNotices(room) {
			if savedDisplayed == nil, policy.sendImdnDisplayed {
				savedDisplayed = true
				core.config?.setInt(section: "app", key: pendingRestoreDisplayedKey, value: 1)
			}
			if savedDisplayed != nil {
				policy.sendImdnDisplayed = false
				onNextCoreTurn? { afterDisplayedNotice(core: core) }
			}
		}
		if !sendsDeliveredNotices(room, messages: [message]) {
			if savedDelivered == nil, policy.sendImdnDelivered {
				savedDelivered = true
				core.config?.setInt(section: "app", key: pendingRestoreKey, value: 1)
			}
			if savedDelivered != nil {
				policy.sendImdnDelivered = false
				onNextCoreTurn? { afterDeliveredNotices(core: core) }
			}
		}
	})

	/// Puts the read switch back after a download from a phone number ended. Core thread.
	static func afterDisplayedNotice(core: Core) {
		guard let saved = savedDisplayed else { return }
		core.imNotifPolicy?.sendImdnDisplayed = saved
		core.config?.setInt(section: "app", key: pendingRestoreDisplayedKey, value: -1)
		savedDisplayed = nil
	}

	/// The SDK sends, at every core start, each delivered notice still marked as owed. Texts from phone numbers owe
	/// none: clears the marks in 1-1 conversations with a phone number, and the delivered marks of group texts sent by
	/// a phone number. Group texts from app users keep theirs: the extension leaves them for the app to send. Before
	/// the core starts. Returns the count.
	@discardableResult
	static func clearOwed(dbPath: String) -> Int {
		guard FileManager.default.fileExists(atPath: dbPath) else { return 0 }
		var db: OpaquePointer?
		guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let handle = db else {
			if db != nil { sqlite3_close(db) }
			return 0
		}
		defer { sqlite3_close(handle) }
		sqlite3_busy_timeout(handle, 500)

		// the database busy (the other process writing): give up at the first wait, so the whole run never blocks
		// more than the one busy timeout
		func busy(_ rc: Int32) -> Bool { return rc == SQLITE_BUSY || rc == SQLITE_LOCKED }
		var cleared = 0
		var rooms: [Int64] = []
		var stmt: OpaquePointer?
		let select = "SELECT cr.id, sa.value FROM chat_room cr JOIN sip_address sa ON sa.id = cr.peer_sip_address_id WHERE (cr.capabilities & 1) <> 0"
		var rc = sqlite3_prepare_v2(handle, select, -1, &stmt, nil)
		if rc == SQLITE_OK {
			while true {
				rc = sqlite3_step(stmt)
				guard rc == SQLITE_ROW else { break }
				guard let text = sqlite3_column_text(stmt, 1) else { continue }
				if PhoneNumberPeer.isNumber(userPart(String(cString: text))) {
					rooms.append(sqlite3_column_int64(stmt, 0))
				}
			}
		}
		sqlite3_finalize(stmt)
		stmt = nil
		if busy(rc) { return 0 }
		for chunk in chunks(rooms) {
			let ids = chunk.map(String.init).joined(separator: ",")
			let update = "UPDATE conference_chat_message_event SET delivery_notification_required = 0, display_notification_required = 0 "
				+ "WHERE direction = 0 AND (delivery_notification_required <> 0 OR display_notification_required <> 0) "
				+ "AND event_id IN (SELECT event_id FROM conference_event WHERE chat_room_id IN (\(ids)))"
			rc = sqlite3_exec(handle, update, nil, nil, nil)
			if rc == SQLITE_OK { cleared += Int(sqlite3_changes(handle)) }
			if busy(rc) { return cleared }
		}

		// group texts (not basic) still owing a delivered notice, by sender: only those from a phone number are cleared
		var senders: [Int64] = []
		let owed = "SELECT DISTINCT sa.id, sa.value FROM conference_chat_message_event m "
			+ "JOIN conference_event e ON e.event_id = m.event_id JOIN chat_room cr ON cr.id = e.chat_room_id "
			+ "JOIN sip_address sa ON sa.id = m.from_sip_address_id "
			+ "WHERE m.delivery_notification_required <> 0 AND m.direction = 0 AND (cr.capabilities & 1) = 0"
		rc = sqlite3_prepare_v2(handle, owed, -1, &stmt, nil)
		if rc == SQLITE_OK {
			while true {
				rc = sqlite3_step(stmt)
				guard rc == SQLITE_ROW else { break }
				guard let text = sqlite3_column_text(stmt, 1) else { continue }
				if PhoneNumberPeer.isNumber(userPart(String(cString: text))) {
					senders.append(sqlite3_column_int64(stmt, 0))
				}
			}
		}
		sqlite3_finalize(stmt)
		if busy(rc) { return cleared }
		for chunk in chunks(senders) {
			let ids = chunk.map(String.init).joined(separator: ",")
			let update = "UPDATE conference_chat_message_event SET delivery_notification_required = 0 "
				+ "WHERE delivery_notification_required <> 0 AND direction = 0 AND from_sip_address_id IN (\(ids)) "
				+ "AND event_id IN (SELECT e.event_id FROM conference_event e JOIN chat_room cr ON cr.id = e.chat_room_id "
				+ "WHERE (cr.capabilities & 1) = 0)"
			rc = sqlite3_exec(handle, update, nil, nil, nil)
			if rc == SQLITE_OK { cleared += Int(sqlite3_changes(handle)) }
			if busy(rc) { return cleared }
		}
		return cleared
	}

	/// Row ids (numbers only, never text from the database) in groups of at most 500 for an IN list
	static func chunks(_ ids: [Int64], size: Int = 500) -> [[Int64]] {
		return stride(from: 0, to: ids.count, by: size).map { Array(ids[$0..<min($0 + size, ids.count)]) }
	}

	/// The user part of a SIP URI: sip:12065551234@example.com;transport=tls -> 12065551234
	static func userPart(_ uri: String) -> String {
		var rest = Substring(uri)
		if let colon = rest.firstIndex(of: ":") { rest = rest[rest.index(after: colon)...] }
		if let at = rest.firstIndex(of: "@") { rest = rest[..<at] }
		if let semi = rest.firstIndex(of: ";") { rest = rest[..<semi] }
		return String(rest)
	}

	/// Whether read notices go to this conversation: not in a 1-1 text with a phone number, nor in a group with a
	/// phone number among its members. Core thread.
	static func sendsReadNotices(_ room: ChatRoom) -> Bool {
		let basic = room.hasCapability(mask: ChatRoom.Capabilities.Basic.rawValue)
		return PhoneNumberPeer.sendsReadNotices(isBasicOneToOne: basic, peerUsername: room.peerAddress?.username,
												memberUsernames: basic ? [] : room.participants.map { $0.address?.username })
	}

	/// Whether delivered notices go out for this batch of texts: not in a 1-1 text with a phone number, not when a
	/// text of the batch is from a phone number, and from the extension in no group. Core thread.
	static func sendsDeliveredNotices(_ room: ChatRoom, messages: [ChatMessage]) -> Bool {
		return PhoneNumberPeer.sendsDeliveredNotices(isBasicOneToOne: room.hasCapability(mask: ChatRoom.Capabilities.Basic.rawValue),
													 peerUsername: room.peerAddress?.username,
													 senderUsernames: messages.map { $0.fromAddress?.username },
													 groupsHeld: holdsGroupDeliveredNotices)
	}

	/// The linphone database in the app group
	static func databasePath(appGroupId: String) -> String? {
		guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupId) else { return nil }
		return container.appendingPathComponent("Library/Application Support/linphone/linphone.db").path
	}
}

/// Notices a phone (SMS/MMS) can never receive: typing ("is composing"), delivered and read notices. The PBX has to
/// drop each of them, a round trip and a script run for nothing, and in a group each one also opens a server room.
enum PhoneNumberPeer {
	/// A US/Canada number in any of the PBX's spellings: 12065551234, +12065551234, 2065551234
	static func isNumber(_ username: String?) -> Bool {
		guard let username, !username.isEmpty else { return false }
		let digits = username.hasPrefix("+") ? String(username.dropFirst()) : username
		guard digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return false }
		let national = digits.count == 11 && digits.hasPrefix("1") ? String(digits.dropFirst()) : digits
		let chars = Array(national)
		return chars.count == 10 && chars[0] >= "2" && chars[3] >= "2"
	}

	/// Typing notices: not to a number (1-1), and not to a group whose other members are all numbers.
	static func sendsTypingNotices(isBasicOneToOne: Bool, peerUsername: String?, memberUsernames: [String?]) -> Bool {
		if isBasicOneToOne { return !isNumber(peerUsername) }
		return memberUsernames.isEmpty || !memberUsernames.allSatisfy { isNumber($0) }
	}

	/// Read notices: not to a number in a 1-1 text, and not in a group with any number among its members (the SDK
	/// sends one to each sender, so app users in such a group get none from this phone either).
	static func sendsReadNotices(isBasicOneToOne: Bool, peerUsername: String?, memberUsernames: [String?]) -> Bool {
		if isBasicOneToOne { return !isNumber(peerUsername) }
		return !memberUsernames.contains { isNumber($0) }
	}

	/// Delivered notices for a batch of received texts: not to a number in a 1-1 text, not when any text of the batch
	/// is from a number, and none in a group when groupsHeld (the notification extension).
	static func sendsDeliveredNotices(isBasicOneToOne: Bool, peerUsername: String?, senderUsernames: [String?],
									  groupsHeld: Bool = false) -> Bool {
		if isBasicOneToOne && isNumber(peerUsername) { return false }
		if !isBasicOneToOne && groupsHeld { return false }
		return !senderUsernames.contains { isNumber($0) }
	}
}

/// The SDK's shared-core state in the app group (UserDefaults ACTIVE_SHARED_CORE, LAST_UPDATE_TIME_SHARED_CORE). The app
/// refreshes the time every `heartbeatSeconds` while its core is On; the SDK's own refresh is every 10 s. Shared by the
/// app and the notification extension.
enum SharedCoreClaim {
	static let stateKey = "ACTIVE_SHARED_CORE"
	static let lastUpdateKey = "LAST_UPDATE_TIME_SHARED_CORE"
	/// shared-core-helpers.h: 0 noCoreStarted, 1 mainCoreStarted
	static let noCoreStarted = 0
	static let mainCoreStarted = 1
	static let heartbeatSeconds = 2
	/// Older than this, "main core started" is left over from an app that was killed or crashed with its core On.
	static let staleAfterMs = 6000

	/// The SDK's clock for LAST_UPDATE_TIME_SHARED_CORE (bctbx_get_cur_time_ms: CLOCK_MONOTONIC, in ms)
	static func clockMs() -> Int {
		var ts = timespec()
		clock_gettime(CLOCK_MONOTONIC, &ts)
		return Int(ts.tv_sec) * 1000 + (Int(ts.tv_nsec) + 500_000) / 1_000_000
	}

	/// True when the state says the app's core runs but nothing has refreshed it for `staleAfterMs`. A time from the
	/// future (the clock restarts at boot) or none at all is stale too.
	static func isStaleMainCore(state: Int, lastUpdateMs: Int, nowMs: Int) -> Bool {
		guard state == mainCoreStarted else { return false }
		guard lastUpdateMs > 0 else { return true }
		let age = nowMs - lastUpdateMs
		return age < 0 || age > staleAfterMs
	}
}
