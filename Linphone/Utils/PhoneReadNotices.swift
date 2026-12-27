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
/// a SIP round trip and a script run. The SDK only has a core-wide switch, so it is set per conversation right before
/// the SDK checks it and put back right after. Used by the app and the notification extension.
enum PhoneReadNotices {
	/// Set while the delivered switch is off for a phone text: the value to put back if the process ended first
	static let pendingRestoreKey = "phone_notices_restore_delivered"

	/// The same for the read switch, turned off while a picture from a phone number finishes downloading
	static let pendingRestoreDisplayedKey = "phone_notices_restore_displayed"

	private static var savedDelivered: Bool?
	private static var savedDisplayed: Bool?

	/// Runs a block on the core queue after the current turn; set by the app. Core thread.
	static var onNextCoreTurn: ((@escaping () -> Void) -> Void)?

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

	/// From the core's message-received callbacks, before the SDK decides on the delivered notice for this
	/// conversation: off for a 1-1 text with a phone number, the normal setting otherwise. Core thread.
	static func beforeDeliveredNotice(core: Core, room: ChatRoom) {
		guard let policy = core.imNotifPolicy else { return }
		let send = sendsReadNotices(room)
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

	/// A picture or file from a phone number: when its download ends in a conversation already read, the SDK sends a
	/// read notice by itself, right after telling the message's listeners. Turns the read switch off at that moment,
	/// and back on at the next core turn. At receipt and before a download. Core thread, app only.
	static func watchDownload(core: Core, room: ChatRoom, message: ChatMessage) {
		guard !message.isOutgoing, !sendsReadNotices(room), message.contents.contains(where: { $0.isFileTransfer }) else { return }
		message.addDelegate(delegate: downloadWatcher)
	}

	private static let downloadWatcher = ChatMessageDelegateStub(onMsgStateChanged: { (message: ChatMessage, state: ChatMessage.State) in
		guard state == .FileTransferDone, let core = message.core, let policy = core.imNotifPolicy else { return }
		if savedDisplayed == nil {
			guard policy.sendImdnDisplayed else { return }
			savedDisplayed = true
			core.config?.setInt(section: "app", key: pendingRestoreDisplayedKey, value: 1)
		}
		policy.sendImdnDisplayed = false
		onNextCoreTurn? { afterDisplayedNotice(core: core) }
	})

	/// Puts the read switch back after a download from a phone number ended. Core thread.
	static func afterDisplayedNotice(core: Core) {
		guard let saved = savedDisplayed else { return }
		core.imNotifPolicy?.sendImdnDisplayed = saved
		core.config?.setInt(section: "app", key: pendingRestoreDisplayedKey, value: -1)
		savedDisplayed = nil
	}

	/// The SDK sends, at every core start, each delivered notice still marked as owed. Texts from phone numbers owe
	/// none: clears the marks in 1-1 conversations with a phone number. Before the core starts. Returns the count.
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

		var rooms: [Int64] = []
		var stmt: OpaquePointer?
		let select = "SELECT cr.id, sa.value FROM chat_room cr JOIN sip_address sa ON sa.id = cr.peer_sip_address_id WHERE (cr.capabilities & 1) <> 0"
		guard sqlite3_prepare_v2(handle, select, -1, &stmt, nil) == SQLITE_OK else { return 0 }
		while sqlite3_step(stmt) == SQLITE_ROW {
			guard let text = sqlite3_column_text(stmt, 1) else { continue }
			if PhoneNumberPeer.isNumber(userPart(String(cString: text))) {
				rooms.append(sqlite3_column_int64(stmt, 0))
			}
		}
		sqlite3_finalize(stmt)
		guard !rooms.isEmpty else { return 0 }

		let ids = rooms.map(String.init).joined(separator: ",")
		let update = "UPDATE conference_chat_message_event SET delivery_notification_required = 0, display_notification_required = 0 "
			+ "WHERE direction = 0 AND (delivery_notification_required <> 0 OR display_notification_required <> 0) "
			+ "AND event_id IN (SELECT event_id FROM conference_event WHERE chat_room_id IN (\(ids)))"
		guard sqlite3_exec(handle, update, nil, nil, nil) == SQLITE_OK else { return 0 }
		return Int(sqlite3_changes(handle))
	}

	/// The user part of a SIP URI: sip:12065551234@example.com;transport=tls -> 12065551234
	static func userPart(_ uri: String) -> String {
		var rest = Substring(uri)
		if let colon = rest.firstIndex(of: ":") { rest = rest[rest.index(after: colon)...] }
		if let at = rest.firstIndex(of: "@") { rest = rest[..<at] }
		if let semi = rest.firstIndex(of: ";") { rest = rest[..<semi] }
		return String(rest)
	}

	/// Whether delivered and read notices go to this conversation: not in a 1-1 text with a phone number
	static func sendsReadNotices(_ room: ChatRoom) -> Bool {
		return PhoneNumberPeer.sendsReadNotices(isBasicOneToOne: room.hasCapability(mask: ChatRoom.Capabilities.Basic.rawValue),
												peerUsername: room.peerAddress?.username)
	}

	/// The linphone database in the app group
	static func databasePath(appGroupId: String) -> String? {
		guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupId) else { return nil }
		return container.appendingPathComponent("Library/Application Support/linphone/linphone.db").path
	}
}

/// Notices a phone (SMS/MMS) can never receive: typing ("is composing") and, for 1-1 texts, delivered and read
/// notices. The PBX has to drop each of them, a round trip and a script run for nothing.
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

	/// Delivered and read notices: not to a number in a 1-1 text. Groups keep them (the group bridge answers them).
	static func sendsReadNotices(isBasicOneToOne: Bool, peerUsername: String?) -> Bool {
		return !(isBasicOneToOne && isNumber(peerUsername))
	}
}
