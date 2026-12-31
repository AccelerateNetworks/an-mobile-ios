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
import linphonesw

/// The PBX ids of the last inbound texts, each with the SIP message (its Call-ID) that brought it first. The PBX can
/// send one text twice (two registration rows for the phone): same X-Message-ID, different Call-IDs. Plain values,
/// no SDK types, so it is tested on its own.
struct RecentMessageIds {
	static let defaultCapacity = 500

	// longest id or conversation kept; anything longer is not a PBX id
	private static let maxPartLength = 512

	private static let separator: Character = "\t"

	let capacity: Int

	// oldest first
	private var order: [String] = []
	private var owners: [String: String] = [:]

	init(capacity: Int = RecentMessageIds.defaultCapacity) {
		self.capacity = max(1, capacity)
	}

	var count: Int { order.count }

	/// nil when either part is empty, too long or could break the stored lines
	static func key(conversation: String, messageId: String) -> String? {
		let conv = conversation.trimmingCharacters(in: .whitespaces)
		let id = messageId.trimmingCharacters(in: .whitespaces)
		if conv.isEmpty || id.isEmpty { return nil }
		if conv.count > maxPartLength || id.count > maxPartLength { return nil }
		if !isSafe(conv) || !isSafe(id) { return nil }
		// ids are UUIDs: the PBX may write them in either case
		return "\(conv)\(separator)\(id.lowercased())"
	}

	private static func isSafe(_ part: String) -> Bool {
		return !part.contains(where: { $0 == separator || $0 == "\n" || $0 == "\r" || $0 == "\r\n" })
	}

	/// Reads serialize()'s text; lines it cannot read are skipped, the newest `capacity` are kept
	static func parse(_ text: String, capacity: Int = RecentMessageIds.defaultCapacity) -> RecentMessageIds {
		var set = RecentMessageIds(capacity: capacity)
		for line in text.split(whereSeparator: { $0 == "\n" || $0 == "\r\n" }) {
			let parts = line.split(separator: separator, omittingEmptySubsequences: false)
			guard parts.count == 3, !parts[2].isEmpty, isSafe(String(parts[2])),
				  let key = key(conversation: String(parts[0]), messageId: String(parts[1])) else { continue }
			set.put(key: key, owner: String(parts[2]))
		}
		return set
	}

	func contains(_ key: String) -> Bool { owners[key] != nil }

	/// The SIP message that first brought `key`, or nil when it is not (or no longer) in the set
	func owner(_ key: String) -> String? { owners[key] }

	/// True when `callId` brought a text that is kept (it was first)
	func isOwner(_ callId: String) -> Bool {
		return !callId.isEmpty && owners.values.contains(callId)
	}

	/// Records that SIP message `owner` brought `key`. True when another SIP message already brought it: `owner` is a
	/// repeated copy. The same message seen twice (a second callback for it) is not a copy.
	mutating func isRepeat(key: String, owner: String) -> Bool {
		if let first = owners[key] { return first != owner }
		put(key: key, owner: owner)
		return false
	}

	/// One line per entry, oldest first
	func serialize() -> String {
		var out = ""
		for key in order {
			guard let owner = owners[key] else { continue }
			out += "\(key)\(RecentMessageIds.separator)\(owner)\n"
		}
		return out
	}

	private mutating func put(key: String, owner: String) {
		if owners[key] != nil { order.removeAll { $0 == key } }
		owners[key] = owner
		order.append(key)
		if order.count > capacity {
			let extra = order.count - capacity
			order.prefix(extra).forEach { owners.removeValue(forKey: $0) }
			order.removeFirst(extra)
		}
	}
}

/// The Call-IDs of the copies deleted lately, newest last. The notification extension reads them: each copy came with
/// its own push, and the one for a deleted copy must show nothing.
struct DroppedCallIds {
	static let defaultCapacity = 100

	let capacity: Int
	private(set) var callIds: [String] = []

	init(capacity: Int = DroppedCallIds.defaultCapacity) {
		self.capacity = max(1, capacity)
	}

	static func parse(_ text: String, capacity: Int = DroppedCallIds.defaultCapacity) -> DroppedCallIds {
		var list = DroppedCallIds(capacity: capacity)
		for line in text.split(whereSeparator: { $0 == "\n" || $0 == "\r\n" }) {
			let id = line.trimmingCharacters(in: .whitespaces)
			if !id.isEmpty && !id.contains("\t") { list.add(id) }
		}
		return list
	}

	func contains(_ callId: String) -> Bool { !callId.isEmpty && callIds.contains(callId) }

	mutating func add(_ callId: String) {
		guard !callId.isEmpty, !callId.contains(where: { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }) else { return }
		callIds.removeAll { $0 == callId }
		callIds.append(callId)
		if callIds.count > capacity { callIds.removeFirst(callIds.count - capacity) }
	}

	func serialize() -> String {
		return callIds.map { $0 + "\n" }.joined()
	}
}

/// Drops the second copy of an inbound text whose X-Message-ID already came in another SIP message. Used by the app
/// and the notification extension: both cores can receive texts, so the ids live in the app group, and each check is
/// one locked read-modify-write of the files (never cached, never locked across an async hop). Anything that goes
/// wrong keeps the text: a duplicate is cheaper than a lost text.
final class InboundMessageDedupe {
	static let header = "X-Message-ID"

	/// What became of the text a push is about
	enum Verdict {
		case kept, dropped, unknown
	}

	private static let TAG = "[InboundDedupe]"
	private static let droppedHereKept = 100

	private let idsURL: URL
	private let droppedURL: URL
	private let lockPath: String
	private let lockTries: Int

	// Call-IDs of the copies this process deleted, for the listeners that run after the deletion
	private let droppedHereLock = NSLock()
	private var droppedHere: [String] = []

	private var coreDelegate: CoreDelegate?

	init(directory: URL, lockTries: Int = 20) {
		try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
		idsURL = directory.appendingPathComponent("an-inbound-message-ids")
		droppedURL = directory.appendingPathComponent("an-inbound-dropped-call-ids")
		lockPath = directory.appendingPathComponent("an-inbound-message-ids.lock").path
		self.lockTries = max(1, lockTries)
	}

	/// The files next to the shared database, in the app group container
	convenience init?(appGroupId: String) {
		guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupId) else { return nil }
		self.init(directory: container.appendingPathComponent("Library/Application Support/linphone", isDirectory: true))
	}

	// MARK: - Core

	/// Add it before every other app delegate: the SDK calls them in the order they were added, so the copy is out of
	/// the database before the others count unread texts or build a notification. Core thread.
	func makeCoreDelegate() -> CoreDelegate {
		if let coreDelegate { return coreDelegate }
		let stub = CoreDelegateStub(onMessageReceived: { [weak self] (_: Core, room: ChatRoom, message: ChatMessage) in
			self?.check(room: room, messages: [message])
		}, onMessagesReceived: { [weak self] (_: Core, room: ChatRoom, messages: [ChatMessage]) in
			self?.check(room: room, messages: messages)
		})
		coreDelegate = stub
		return stub
	}

	/// Deletes each copy of a text already brought by another SIP message. Core thread.
	func check(room: ChatRoom, messages: [ChatMessage]) {
		for message in messages where !message.isOutgoing {
			let pbxId = message.getCustomHeader(headerName: InboundMessageDedupe.header)
			if pbxId.isEmpty { continue }
			// the SIP message's own id: tells the copies apart, and the push for each copy carries it
			let callId = message.callId
			if callId.isEmpty { continue }
			let conversation = InboundMessageDedupe.conversation(room)
			if isRepeat(conversation: conversation, pbxId: pbxId, callId: callId) {
				Log.warn("\(InboundMessageDedupe.TAG) Text [\(pbxId)] came again in a second SIP message [\(callId)], deleting this copy")
				room.deleteMessage(message: message)
			}
		}
	}

	/// True for a copy this process deleted: show it nowhere
	func wasDropped(_ message: ChatMessage?) -> Bool {
		guard let callId = message?.callId, !callId.isEmpty else { return false }
		droppedHereLock.lock()
		defer { droppedHereLock.unlock() }
		return droppedHere.contains(callId)
	}

	static func conversation(_ room: ChatRoom) -> String {
		if let identifier = room.identifier, !identifier.isEmpty { return identifier }
		return "\(room.localAddress?.asStringUriOnly() ?? "")~\(room.peerAddress?.asStringUriOnly() ?? "")"
	}

	// MARK: - Store

	/// Records the text. True when another SIP message brought it first: `callId` is a copy to delete. False when the
	/// files could not be locked or read.
	func isRepeat(conversation: String, pbxId: String, callId: String) -> Bool {
		guard !callId.isEmpty, let key = RecentMessageIds.key(conversation: conversation, messageId: pbxId) else { return false }
		let repeated: Bool? = withLock {
			var ids = RecentMessageIds.parse(read(idsURL))
			let known = ids.contains(key)
			if ids.isRepeat(key: key, owner: callId) {
				var dropped = DroppedCallIds.parse(read(droppedURL))
				dropped.add(callId)
				write(dropped.serialize(), to: droppedURL)
				return true
			}
			// every new id at once: a process woken by a push can be killed right after the text
			if !known { write(ids.serialize(), to: idsURL) }
			return false
		}
		if repeated == true {
			droppedHereLock.lock()
			droppedHere.removeAll { $0 == callId }
			droppedHere.append(callId)
			if droppedHere.count > InboundMessageDedupe.droppedHereKept { droppedHere.removeFirst() }
			droppedHereLock.unlock()
		}
		return repeated ?? false
	}

	/// What became of the text this Call-ID brought, as far as the files tell
	func verdict(callId: String) -> Verdict {
		guard !callId.isEmpty else { return .unknown }
		return withLock { () -> Verdict in
			if DroppedCallIds.parse(read(droppedURL)).contains(callId) { return .dropped }
			if RecentMessageIds.parse(read(idsURL)).isOwner(callId) { return .kept }
			return .unknown
		} ?? .unknown
	}

	/// The extension, for a text the app's core received: the SDK hands it over before the app's delegates run, so
	/// the app may still be deciding. Waits up to `timeout` for a verdict; a text without an X-Message-ID never gets
	/// one and shows after the wait.
	func waitForVerdict(callId: String, timeout: TimeInterval, step: TimeInterval = 0.05) -> Verdict {
		let deadline = Date().addingTimeInterval(timeout)
		while true {
			let result = verdict(callId: callId)
			if result != .unknown || Date() >= deadline { return result }
			Thread.sleep(forTimeInterval: step)
		}
	}

	// Exclusive app-group lock, never waited on for long (the extension has a short time budget and the app must not
	// be suspended holding it). nil when it stays busy.
	private func withLock<T>(_ body: () -> T) -> T? {
		let fd = open(lockPath, O_CREAT | O_RDWR, 0o600)
		guard fd >= 0 else {
			Log.error("\(InboundMessageDedupe.TAG) Cannot open the lock file (errno \(errno)), keeping the text")
			return nil
		}
		defer { close(fd) }
		var locked = false
		for attempt in 0..<lockTries {
			if flock(fd, LOCK_EX | LOCK_NB) == 0 {
				locked = true
				break
			}
			if errno != EWOULDBLOCK && errno != EINTR { break }
			if attempt + 1 < lockTries { usleep(10_000) }
		}
		guard locked else {
			Log.warn("\(InboundMessageDedupe.TAG) Lock busy, keeping the text")
			return nil
		}
		defer { _ = flock(fd, LOCK_UN) }
		return body()
	}

	private func read(_ url: URL) -> String {
		guard let data = try? Data(contentsOf: url) else { return "" }
		return String(decoding: data, as: UTF8.self)
	}

	private func write(_ text: String, to url: URL) {
		do {
			try Data(text.utf8).write(to: url, options: [.atomic])
		} catch {
			Log.error("\(InboundMessageDedupe.TAG) Failed to write [\(url.lastPathComponent)]: \(error)")
		}
	}
}
