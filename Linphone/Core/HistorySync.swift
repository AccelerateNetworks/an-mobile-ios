/*
 * Accelerate Networks: call and text history backfill from the PBX history API (app/an_history/api.php).
 *
 * Provisioning sets [app] history_api_url (this device's own API URL) and [app] history_api_token (a per-device
 * token, only ever sent in the Authorization header). Empty = feature off. The first sync fetches
 * [app] history_sync_days (default 30) days, later syncs only what the server added since the stored cursor.
 * All pages are fetched first, then one core-queue task imports everything with the SDK's silent import
 * (liblinphone patch 0005): no callback, notification, missed call or unread count change. Because nothing
 * fires, the lists and badges are refreshed here (anHistoryImported).
 * Logs carry counts only: never the token, numbers or message text.
 */

import Foundation
import SwiftUI
import linphonesw

extension Notification.Name {
	/// Posted on the main queue after an import batch. userInfo["rooms"]: [String] identifiers of the
	/// conversations that received messages.
	static let anHistoryImported = Notification.Name("anHistoryImported")
}

struct HistoryApiConfig: Equatable {
	let url: String
	let token: String

	static let urlKey = "history_api_url"
	static let tokenKey = "history_api_token"
	static let daysKey = "history_sync_days"
	static let callsCursorKey = "history_calls_cursor"
	static let textsCursorKey = "history_texts_cursor"
	static let cursorUrlKey = "history_cursor_url"
	/// JSON {server id: time} of group texts skipped while their room did not exist; asked for again each sync
	static let groupPendingKey = "history_group_pending"

	/// Must run on the core queue.
	static func from(core: Core) -> HistoryApiConfig? {
		let url = core.config?.getString(section: "app", key: urlKey, defaultString: "") ?? ""
		let token = core.config?.getString(section: "app", key: tokenKey, defaultString: "") ?? ""
		return from(url: url, token: token)
	}

	static func from(url: String, token: String) -> HistoryApiConfig? {
		let url = url.trimmingCharacters(in: .whitespaces)
		let token = token.trimmingCharacters(in: .whitespaces)
		guard isAllowedUrl(url), URL(string: url) != nil,
			  token.count == 64, token.allSatisfy({ $0.isHexDigit }) else {
			return nil
		}
		return HistoryApiConfig(url: url, token: token)
	}

	/// Debug builds: plain http to the local mock server (media URLs it hands out).
	static func isDebugHttp(_ url: String) -> Bool {
#if DEBUG
		let lower = url.lowercased()
		return lower.hasPrefix("http://127.0.0.1:") || lower.hasPrefix("http://localhost:")
#else
		return false
#endif
	}

	private static func isAllowedUrl(_ url: String) -> Bool {
		let lower = url.lowercased()
		if lower.hasPrefix("https://") { return true }
#if DEBUG
		// Local mock server, debug builds only
		if lower.hasPrefix("http://127.0.0.1:") || lower.hasPrefix("http://localhost:") { return true }
#endif
		return false
	}

	/// The API URL plus extra query items; the token is never added here.
	func url(_ items: [URLQueryItem]) -> URL? {
		guard var comps = URLComponents(string: url) else { return nil }
		comps.queryItems = (comps.queryItems ?? []) + items
		return comps.url
	}

	func request(_ items: [URLQueryItem]) -> URLRequest? {
		guard let url = url(items) else { return nil }
		var req = URLRequest(url: url)
		req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
		return req
	}
}

struct HistoryCallItem: Decodable {
	let id: String
	let direction: String
	let status: String
	let remoteNumber: String?
	let start: Int
	let answer: Int?
	let duration: Int?
	let hasRecording: Bool?
	let hasTranscript: Bool?
	/// false: a ring group or queue call this extension was not on (it rang here, or would have)
	let mine: Bool?
	/// recorded, transcript not written yet: asked again with action=flags
	let transcriptPending: Bool?

	enum CodingKeys: String, CodingKey {
		case id, direction, status, start, answer, duration, mine
		case remoteNumber = "remote_number"
		case hasRecording = "has_recording"
		case hasTranscript = "has_transcript"
		case transcriptPending = "transcript_pending"
	}
}

struct HistoryFlagsItem: Decodable {
	let id: String
	let hasRecording: Bool?
	let hasTranscript: Bool?
	let transcriptPending: Bool?

	enum CodingKeys: String, CodingKey {
		case id
		case hasRecording = "has_recording"
		case hasTranscript = "has_transcript"
		case transcriptPending = "transcript_pending"
	}
}

struct HistoryFlagsAnswer: Decodable {
	let items: [HistoryFlagsItem]
}

struct HistoryTextMedia: Decodable {
	let contentType: String?
	let name: String?
	let size: Int?
	/// signed for this device, valid a day; action=media_url gives a fresh one
	let url: String?

	enum CodingKeys: String, CodingKey {
		case name, size, url
		case contentType = "content_type"
	}
}

struct HistoryTextItem: Decodable {
	let id: String
	let direction: String
	let remoteNumber: String?
	let remoteE164: String?
	let groupId: String?
	let time: Int
	let text: String?
	let media: HistoryTextMedia?
	let members: [String]?
	let groupName: String?
	/// conference address (with conf-id) of the bridged group room live group messages use; nil = none
	let groupRoom: String?
	let groupRoomAliases: [String]?

	enum CodingKeys: String, CodingKey {
		case id, direction, time, text, media, members
		case remoteNumber = "remote_number"
		case remoteE164 = "remote_e164"
		case groupId = "group_id"
		case groupName = "group_name"
		case groupRoom = "group_room"
		case groupRoomAliases = "group_room_aliases"
	}
}

struct HistoryPage<Item: Decodable>: Decodable {
	let items: [Item]
	let nextCursor: String?
	let more: Bool?

	enum CodingKeys: String, CodingKey {
		case items, more
		case nextCursor = "next_cursor"
	}
}

enum HistorySyncError: Error {
	case unauthorized
	case http(Int)
	case network
	case decode
}

struct HistorySyncResult {
	var callsFetched = 0
	var callsImported = 0
	var callsDuplicate = 0
	var textsFetched = 0
	var textsImported = 0
	var textsDuplicate = 0
	var textsSkippedGroup = 0
	var textsSkippedMedia = 0
	var failed = 0

	var summary: String {
		"calls \(callsImported)/\(callsFetched) imported (\(callsDuplicate) dup), texts \(textsImported)/\(textsFetched) imported (\(textsDuplicate) dup, \(textsSkippedGroup) group, \(textsSkippedMedia) media skipped), \(failed) failed"
	}
}

/// Per PBX call id (CallLog.refKey): recording, transcript, transcript still pending, and whether the call
/// was this extension's own. Kept between launches. Main queue only.
final class HistoryRecordingStore: ObservableObject {
	static let shared = HistoryRecordingStore()

	struct Flags: Codable, Equatable {
		let recording: Bool
		let transcript: Bool
		var notMine: Bool = false
		var pending: Bool = false

		init(recording: Bool, transcript: Bool, notMine: Bool = false, pending: Bool = false) {
			self.recording = recording
			self.transcript = transcript
			self.notMine = notMine
			self.pending = pending
		}

		// files written before notMine/pending existed decode with both false
		init(from decoder: Decoder) throws {
			let c = try decoder.container(keyedBy: CodingKeys.self)
			recording = try c.decodeIfPresent(Bool.self, forKey: .recording) ?? false
			transcript = try c.decodeIfPresent(Bool.self, forKey: .transcript) ?? false
			notMine = try c.decodeIfPresent(Bool.self, forKey: .notMine) ?? false
			pending = try c.decodeIfPresent(Bool.self, forKey: .pending) ?? false
		}

		var hasMedia: Bool { recording || transcript }
	}

	@Published private(set) var flags: [String: Flags] = [:]

	private static var fileUrl: URL {
		let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
		return dir.appendingPathComponent("an-history-recordings.json")
	}

	private init() {
		if let data = try? Data(contentsOf: HistoryRecordingStore.fileUrl),
		   let decoded = try? JSONDecoder().decode([String: Flags].self, from: data) {
			flags = decoded
		}
		updatePendingSnapshot()
	}

	func flags(for refKey: String?) -> Flags? {
		guard let refKey, !refKey.isEmpty else { return nil }
		return flags[refKey]
	}

	/// An imported call (call id "pbx:...") the PBX marked as not this extension's own. Live calls rang this phone: always mine.
	func isNotMine(callId: String, refKey: String) -> Bool {
		guard callId.hasPrefix("pbx:"), !refKey.isEmpty else { return false }
		return flags[refKey]?.notMine == true
	}

	// ids waiting for a transcript, readable from any queue (the sync starts on whichever queue triggered it)
	private let pendingLock = NSLock()
	private var pendingSnapshot: [String] = []

	func pendingIds(limit: Int = 100) -> [String] {
		pendingLock.lock()
		defer { pendingLock.unlock() }
		return Array(pendingSnapshot.prefix(limit))
	}

	private func updatePendingSnapshot() {
		let ids = flags.filter { $0.value.pending }.map { $0.key }
		pendingLock.lock()
		pendingSnapshot = ids
		pendingLock.unlock()
	}

	/// Main queue only.
	func merge(_ new: [String: Flags]) {
		guard !new.isEmpty else { return }
		flags.merge(new) { _, latest in latest }
		updatePendingSnapshot()
		let snapshot = flags
		DispatchQueue.global(qos: .utility).async {
			let url = HistoryRecordingStore.fileUrl
			try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
			if let data = try? JSONEncoder().encode(snapshot) {
				try? data.write(to: url, options: .atomic)
			}
		}
	}
}

final class HistorySync {
	static let shared = HistorySync()
	static let TAG = "[HistorySync]"

	static let pageLimit = 200
	static let maxPages = 200
	static let callMatchWindow = 60
	static let textMatchWindow = 300

	private let lock = NSLock()
	private var running = false

	private let session: URLSession = {
		let conf = URLSessionConfiguration.ephemeral
		conf.timeoutIntervalForRequest = 20
		conf.timeoutIntervalForResource = 120
		conf.requestCachePolicy = .reloadIgnoringLocalCacheData
		conf.httpCookieStorage = nil
		return URLSession(configuration: conf)
	}()

	/// Must run on the core queue.
	static func isConfigured(core: Core) -> Bool {
		HistoryApiConfig.from(core: core) != nil
	}

	/// Core starts seen, counted on the core queue: an import in chunks stops when the core started again in between
	private var coreStarts = 0

	/// The core is On: every foreground start, and after provisioning. Must run on the core queue.
	func onCoreStarted(core: Core) {
		coreStarts += 1
		guard HistorySync.isConfigured(core: core) else { return }
		DispatchQueue.main.async {
			// The core also starts in the background for a VoIP push; sync when the app is in use
			guard UIApplication.shared.applicationState != .background else { return }
			self.sync(reason: "core-on")
		}
	}

	/// Starts a sync unless one is running. completion runs on the main queue; nil = nothing done.
	func sync(reason: String, completion: ((Result<HistorySyncResult, HistorySyncError>?) -> Void)? = nil) {
		lock.lock()
		if running {
			lock.unlock()
			Log.info("\(HistorySync.TAG) Sync already running, ignoring trigger [\(reason)]")
			DispatchQueue.main.async { completion?(nil) }
			return
		}
		running = true
		lock.unlock()

		let finish: (Result<HistorySyncResult, HistorySyncError>?) -> Void = { result in
			self.lock.lock()
			self.running = false
			self.lock.unlock()
			DispatchQueue.main.async { completion?(result) }
		}

		let pendingIds = HistoryRecordingStore.shared.pendingIds()

		CoreContext.shared.doOnCoreQueue { core in
			guard let config = HistoryApiConfig.from(core: core) else {
				finish(nil)
				return
			}
			let appConfig = core.config
			// Cursors belong to the URL (domain, extension, device) they were issued for
			let sameUrl = (appConfig?.getString(section: "app", key: HistoryApiConfig.cursorUrlKey, defaultString: "") ?? "") == config.url
			let callsCursor = sameUrl ? (appConfig?.getString(section: "app", key: HistoryApiConfig.callsCursorKey, defaultString: "") ?? "") : ""
			let textsCursor = sameUrl ? (appConfig?.getString(section: "app", key: HistoryApiConfig.textsCursorKey, defaultString: "") ?? "") : ""
			let days = appConfig?.getInt(section: "app", key: HistoryApiConfig.daysKey, defaultValue: 30) ?? 30

			Log.info("\(HistorySync.TAG) Sync [\(reason)]: calls \(callsCursor.isEmpty ? "first sync, \(days) days" : "since cursor"), texts \(textsCursor.isEmpty ? "first sync, \(days) days" : "since cursor")")

			self.fetchAll(config: config, action: "calls", type: HistoryCallItem.self, cursor: callsCursor, days: days) { callsResult in
				switch callsResult {
				case .failure(let error):
					HistorySync.logFailure(error)
					finish(.failure(error))
				case .success(let calls):
					let fetchedIds = Set(calls.items.map { $0.id })
					self.refreshFlags(config: config, ids: pendingIds.filter { !fetchedIds.contains($0) })
					self.fetchAll(config: config, action: "texts", type: HistoryTextItem.self, cursor: textsCursor, days: days) { textsResult in
						switch textsResult {
						case .failure(let error):
							HistorySync.logFailure(error)
							finish(.failure(error))
						case .success(let texts):
							CoreContext.shared.doOnCoreQueue { core in
								let fetched = Set(texts.items.map { $0.id })
								let retry = HistorySync.groupPending(core: core, sameUrl: sameUrl).filter { !fetched.contains($0) }
								self.retryGroups(config: config, ids: retry) { again in
									CoreContext.shared.doOnCoreQueue { core in
										self.importAll(core: core, config: config, calls: calls,
															texts: (texts.items + again.items, texts.cursor), asked: again.asked, completion: finish)
									}
								}
							}
						}
					}
				}
			}
		}
	}

	// MARK: Group texts skipped before their room existed

	static let groupPendingMaxAge = 90 * 24 * 3600

	/// Must run on the core queue. Oldest first, at most 100; entries past the 90-day window are left out (and
	/// dropped at the next save). A different history URL starts over.
	static func groupPending(core: Core, sameUrl: Bool) -> [String] {
		guard sameUrl else {
			core.config?.setString(section: "app", key: HistoryApiConfig.groupPendingKey, value: "")
			return []
		}
		let now = Int(Date().timeIntervalSince1970)
		return loadGroupPending(core: core).filter { now - $0.value <= groupPendingMaxAge }
			.sorted { $0.value < $1.value }.prefix(100).map { $0.key }
	}

	static func loadGroupPending(core: Core) -> [String: Int] {
		let raw = core.config?.getString(section: "app", key: HistoryApiConfig.groupPendingKey, defaultString: "") ?? ""
		guard let data = raw.data(using: .utf8), !raw.isEmpty,
			  let dict = try? JSONDecoder().decode([String: Int].self, from: data) else { return [:] }
		return dict
	}

	static func saveGroupPending(core: Core, _ pending: [String: Int]) {
		let now = Int(Date().timeIntervalSince1970)
		let kept = pending.filter { now - $0.value <= groupPendingMaxAge }
		let json = (try? JSONEncoder().encode(kept)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
		core.config?.setString(section: "app", key: HistoryApiConfig.groupPendingKey, value: kept.isEmpty ? "" : json)
	}

	/// Asks the PBX again for skipped group texts (action=texts&ids=). Failures only log: they stay pending.
	private func retryGroups(config: HistoryApiConfig, ids: [String],
							 _ completion: @escaping ((items: [HistoryTextItem], asked: [String])) -> Void) {
		guard !ids.isEmpty,
			  let req = config.request([URLQueryItem(name: "action", value: "texts"), URLQueryItem(name: "ids", value: ids.joined(separator: ","))]) else {
			completion(([], []))
			return
		}
		session.dataTask(with: req) { data, response, error in
			guard HistorySync.check(response, error) == nil, let data,
				  let page = try? JSONDecoder().decode(HistoryPage<HistoryTextItem>.self, from: data) else {
				Log.warn("\(HistorySync.TAG) Group re-read failed, will ask again next sync")
				completion(([], []))
				return
			}
			Log.info("\(HistorySync.TAG) Asked again for \(ids.count) skipped group text(s), \(page.items.filter { $0.groupRoom?.isEmpty == false }.count) have a room now")
			completion((page.items, ids))
		}.resume()
	}

	/// Imported pictures (image types only) follow the auto-download setting like received ones, small images only
	/// (at most 5 MB and the setting's own limit), newest first, 50 per sync; everything else stays tap to load.
	/// The app fetches them with the URL the sync just got and hands the file to the SDK (importedFileDownloaded):
	/// no SDK transfer, so no message state change. Core queue.
	private func autoDownload(core: Core, pictures: [(message: ChatMessage, url: String)]) {
		let limit = core.maxSizeForAutoDownloadIncomingFiles
		guard limit >= 0, !pictures.isEmpty else { return }
		let cap = 5 * 1024 * 1024
		let max = limit == 0 ? cap : min(limit, cap)
		let dir = FileUtil.sharedContainerUrl().appendingPathComponent("Library").appendingPathComponent("Images")
		try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
		var jobs: [(message: ChatMessage, url: URL, dest: URL)] = []
		for picture in pictures.sorted(by: { $0.message.time > $1.message.time }) {
			if jobs.count >= 50 { break }
			guard let url = URL(string: picture.url),
				  let content = picture.message.contents.first(where: { $0.isFileTransfer }), let name = content.name, !name.isEmpty,
				  content.fileSize > 0, content.fileSize <= max else { continue }
			let safe = name.replacingOccurrences(of: "/", with: "_")
			var dest = dir.appendingPathComponent(safe)
			var counter = 1
			while FileManager.default.fileExists(atPath: dest.path) || jobs.contains(where: { $0.dest == dest }) {
				dest = dir.appendingPathComponent("\(counter)_\(safe)")
				counter += 1
			}
			jobs.append((picture.message, url, dest))
		}
		guard !jobs.isEmpty else { return }
		Log.info("\(HistorySync.TAG) Auto-downloading \(jobs.count) imported picture(s)")
		for job in jobs {
			session.downloadTask(with: job.url) { tmp, response, error in
				var ok = false
				let size = tmp.flatMap { (try? FileManager.default.attributesOfItem(atPath: $0.path))?[.size] as? Int } ?? 0
				if error == nil, let tmp, (response as? HTTPURLResponse)?.statusCode == 200, size > 0, size <= max {
					ok = (try? FileManager.default.moveItem(at: tmp, to: job.dest)) != nil
				}
				CoreContext.shared.doOnCoreQueue { _ in
					if ok {
						job.message.importedFileDownloaded = job.dest.path
						ok = job.message.contents.contains { $0.isFile && $0.filePath == job.dest.path }
					}
					if !ok {
						try? FileManager.default.removeItem(at: job.dest)
						Log.warn("\(HistorySync.TAG) Auto-download of an imported picture failed, it stays tap to load")
					}
				}
			}.resume()
		}
	}

	/// Transcripts are written minutes after the call, after the cursor passed it: re-read the flags of calls
	/// still waiting for one. Failures only log; the next sync asks again.
	private func refreshFlags(config: HistoryApiConfig, ids: [String]) {
		guard !ids.isEmpty,
			  let req = config.request([URLQueryItem(name: "action", value: "flags"), URLQueryItem(name: "ids", value: ids.prefix(100).joined(separator: ","))]) else { return }
		session.dataTask(with: req) { data, response, error in
			guard HistorySync.check(response, error) == nil, let data,
				  let answer = try? JSONDecoder().decode(HistoryFlagsAnswer.self, from: data) else {
				Log.warn("\(HistorySync.TAG) Flags refresh failed, will ask again on the next sync")
				return
			}
			let byId = Swift.Dictionary(answer.items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
			DispatchQueue.main.async {
				let store = HistoryRecordingStore.shared
				var updated: [String: HistoryRecordingStore.Flags] = [:]
				for id in ids {
					let old = store.flags(for: id)
					let f = byId[id]
					// left out = no longer in scope: stop asking
					updated[id] = HistoryRecordingStore.Flags(recording: f?.hasRecording == true, transcript: f?.hasTranscript == true,
															  notMine: old?.notMine ?? false, pending: f?.transcriptPending == true)
				}
				store.merge(updated)
				Log.info("\(HistorySync.TAG) Re-read flags of \(ids.count) call(s) waiting for a transcript, \(answer.items.filter { $0.hasTranscript == true }.count) now have one")
			}
		}.resume()
	}

	private static func logFailure(_ error: HistorySyncError) {
		if case .unauthorized = error {
			// Token or device revoked: stop, keep everything already imported, cursors untouched
			Log.warn("\(HistorySync.TAG) History API refused this device (401), nothing imported")
		} else {
			Log.warn("\(HistorySync.TAG) Sync failed (\(error)), nothing imported, will retry on the next trigger")
		}
	}

	/// Fetches every page until more=false. completion runs on a URLSession queue.
	private func fetchAll<Item: Decodable>(config: HistoryApiConfig, action: String, type: Item.Type, cursor: String, days: Int,
										   completion: @escaping (Result<(items: [Item], cursor: String), HistorySyncError>) -> Void) {
		var all: [Item] = []
		func page(_ since: String, _ count: Int) {
			var query = [URLQueryItem(name: "action", value: action), URLQueryItem(name: "limit", value: String(HistorySync.pageLimit))]
			if cursor.isEmpty {
				query.append(URLQueryItem(name: "days", value: String(days)))
			}
			if !since.isEmpty {
				query.append(URLQueryItem(name: "since", value: since))
			}
			guard let req = config.request(query) else {
				completion(.failure(.network))
				return
			}
			session.dataTask(with: req) { data, response, error in
				guard error == nil, let http = response as? HTTPURLResponse else {
					completion(.failure(.network))
					return
				}
				if http.statusCode == 401 {
					completion(.failure(.unauthorized))
					return
				}
				guard http.statusCode == 200 else {
					completion(.failure(.http(http.statusCode)))
					return
				}
				guard let data, let decoded = try? JSONDecoder().decode(HistoryPage<Item>.self, from: data) else {
					completion(.failure(.decode))
					return
				}
				all.append(contentsOf: decoded.items)
				let next = decoded.nextCursor ?? since
				if decoded.more == true && !decoded.items.isEmpty && next != since && count + 1 < HistorySync.maxPages {
					page(next, count + 1)
				} else {
					completion(.success((all, next)))
				}
			}.resume()
		}
		page(cursor, 0)
	}

	static func callStatus(_ status: String, incoming: Bool) -> Call.Status {
		switch status {
		case "answered": return .Success
		case "answered_elsewhere": return .AcceptedElsewhere
		case "declined": return incoming ? .Declined : .Aborted
		default: return incoming ? .Missed : .Aborted
		}
	}

	/// The remote party in the form this app gives live calls: a valid number becomes E.164 on the account's
	/// identity (LinphoneUtils.interpretUrl, as for a dialed number), anything else (extensions) stays as is.
	private static func remoteCallAddress(core: Core, account: Account, number: String?) -> Address? {
		let trimmed = (number ?? "").trimmingCharacters(in: .whitespaces)
		guard !trimmed.isEmpty else { return nil }
		if let address = LinphoneUtils.interpretUrl(core: core, url: trimmed, account: account) {
			return address
		}
		// Core.interpretUrl needs a default account; an extension still belongs on this account's domain
		guard !trimmed.contains("@"), !trimmed.contains(":"),
			  let address = account.params?.identityAddress?.clone(),
			  (try? address.setUsername(newValue: trimmed)) != nil,
			  (try? address.setDisplayname(newValue: nil)) != nil else {
			return nil
		}
		address.clean()
		return address
	}

	/// Basic (SIP MESSAGE) 1-1 room parameters for this account: a sync never creates a server-side room.
	private static func basicRoomParams(core: Core, account: Account) -> ConferenceParams? {
		guard let params = try? core.createConferenceParams(conference: nil) else { return nil }
		params.chatEnabled = true
		params.groupEnabled = false
		params.subject = NSLocalizedString("conversation_one_to_one_hidden_subject", comment: "")
		params.account = account
		guard let chatParams = params.chatParams else { return nil }
		chatParams.ephemeralLifetime = 0
		chatParams.backend = ChatRoom.Backend.Basic
		params.securityLevel = Conference.SecurityLevel.None
		return params
	}

	/// The 1-1 room for a number, found or created the way the app opens a conversation for a number
	/// (getChatPeerAddress + searchOneToOneChatRoom), Basic backend only. Must run on the core queue.
	private static func room(core: Core, account: Account, number: String?, cache: inout [String: ChatRoom]) -> ChatRoom? {
		guard let remote = remoteCallAddress(core: core, account: account, number: number) else { return nil }
		let peer = LinphoneUtils.getChatPeerAddress(address: remote, account: account, quiet: true)
		let key = peer.asStringUriOnly()
		if let cached = cache[key] { return cached }
		guard let params = basicRoomParams(core: core, account: account) else { return nil }
		let local = account.params?.identityAddress
		var room = LinphoneUtils.searchOneToOneChatRoom(core: core, params: params, localAddress: local, participants: [peer])
		if let found = room, !found.hasCapability(mask: ChatRoom.Capabilities.Basic.rawValue) {
			room = nil
		}
		if room == nil {
			room = try? core.createChatRoom(params: params, participants: [peer])
		}
		if let room { cache[key] = room }
		return room
	}

	/// The group chat room of a bridged webtexting group: the one this device already has (main conf-id or one the
	/// bridge maps to the same group), else stored by the SDK without contacting the conference server.
	private static func groupRoom(core: Core, account: Account, domain: String, item: HistoryTextItem,
								  cache: inout [String: ChatRoom]) -> ChatRoom? {
		guard let roomAddress = item.groupRoom, !roomAddress.isEmpty else { return nil }
		if let cached = cache[roomAddress] { return cached }
		func confId(_ s: String) -> String? {
			guard let r = s.range(of: ";conf-id=") else { return nil }
			return String(s[r.upperBound...].prefix(while: { $0 != ";" && $0 != ">" }))
		}
		var ids = Set<String>()
		([roomAddress] + (item.groupRoomAliases ?? [])).compactMap { confId($0) }.forEach { ids.insert($0) }
		if let found = core.chatRooms.first(where: { r in
			r.account === account && (r.peerAddress.flatMap { confId($0.asStringUriOnly()) }.map { ids.contains($0) } ?? false)
		}) {
			cache[roomAddress] = found
			return found
		}
		guard let address = core.interpretUrl(url: roomAddress, applyInternationalPrefix: false) else { return nil }
		let participants: [Address] = (item.members ?? []).compactMap { m in
			let n = m.filter { $0.isNumber }
			return n.isEmpty ? nil : core.interpretUrl(url: "sip:\(n)@\(domain)", applyInternationalPrefix: false)
		}
		let name = item.groupName?.trimmingCharacters(in: .whitespaces) ?? ""
		let subject = name.isEmpty ? String(participants.map { $0.username ?? "" }.joined(separator: ", ").prefix(120)) : name
		let room = core.importGroupChatRoom(account: account, conferenceAddress: address, subject: subject, participants: participants)
		if let room { cache[roomAddress] = room }
		return room
	}

	/// Items imported per core-queue task. A first sync can bring thousands of items at a few ms each: in one
	/// task the core queue (calls, registration, opening a conversation) would wait for all of them.
	static let importChunk = 100

	/// State of one import, carried from chunk to chunk. Core queue only.
	private final class ImportRun {
		let config: HistoryApiConfig
		let account: Account
		let local: Address
		let calls: [HistoryCallItem]
		let texts: [HistoryTextItem]
		let callsCursor: String
		let textsCursor: String
		var result = HistorySyncResult()
		var recordingFlags: [String: HistoryRecordingStore.Flags] = [:]
		var touchedRooms = Set<String>()
		var groupPending: [String: Int]
		var pictures: [(message: ChatMessage, url: String)] = []
		var rooms: [String: ChatRoom] = [:]
		var groupRooms: [String: ChatRoom] = [:]
		var seen = Set<String>()
		var next = 0
		var batched = false
		/// HistorySync.coreStarts when the import started
		let coreStart: Int

		init(config: HistoryApiConfig, account: Account, local: Address, calls: (items: [HistoryCallItem], cursor: String),
			 texts: (items: [HistoryTextItem], cursor: String), groupPending: [String: Int], coreStart: Int) {
			self.coreStart = coreStart
			self.config = config
			self.account = account
			self.local = local
			self.calls = calls.items.sorted(by: { $0.start < $1.start })
			self.texts = texts.items.sorted(by: { $0.time < $1.time })
			self.callsCursor = calls.cursor
			self.textsCursor = texts.cursor
			self.groupPending = groupPending
			result.callsFetched = calls.items.count
			result.textsFetched = texts.items.count
		}

		var total: Int { calls.count + texts.count }
	}

	/// Imports everything fetched in chunks of importChunk items, one core-queue task and one SDK import batch each,
	/// so other core work runs in between. Cursors are saved after the last chunk only: a sync cut short (core
	/// stopped, app killed) is fetched again and the SDK drops what it already has. completion runs on the core queue.
	private func importAll(core: Core, config: HistoryApiConfig,
						   calls: (items: [HistoryCallItem], cursor: String),
						   texts: (items: [HistoryTextItem], cursor: String), asked: [String] = [],
						   completion: @escaping (Result<HistorySyncResult, HistorySyncError>?) -> Void) {
		guard core.globalState == .On else {
			Log.warn("\(HistorySync.TAG) Core stopped before the import, nothing imported, will retry")
			completion(nil)
			return
		}
		guard let account = core.defaultAccount ?? core.accountList.first,
			  let local = account.params?.identityAddress?.clone() else {
			Log.warn("\(HistorySync.TAG) No account, nothing imported")
			completion(nil)
			return
		}
		local.clean()
		var groupPending = HistorySync.loadGroupPending(core: core)
		// asked for again but no longer returned (deleted, out of the window): stop asking
		let returned = Set(texts.items.map { $0.id })
		for id in asked where !returned.contains(id) { groupPending.removeValue(forKey: id) }
		let run = ImportRun(config: config, account: account, local: local, calls: calls, texts: texts, groupPending: groupPending, coreStart: coreStarts)
		importChunk(core: core, run: run, completion: completion)
	}

	private func importChunk(core: Core, run: ImportRun, completion: @escaping (Result<HistorySyncResult, HistorySyncError>?) -> Void) {
		guard core.globalState == .On else {
			Log.warn("\(HistorySync.TAG) Core stopped during the import (\(run.next)/\(run.total) done), cursors kept, will retry")
			completion(nil)
			return
		}
		guard HistoryApiConfig.from(core: core) == run.config else {
			Log.warn("\(HistorySync.TAG) Provisioning changed during the sync, dropping this batch")
			completion(nil)
			return
		}
		let end = min(run.next + HistorySync.importChunk, run.total)
		let batched = core.beginHistoryImport()
		run.batched = run.batched || batched
		do {
			defer {
				if batched { core.endHistoryImport() }
			}
			while run.next < end {
				if run.next < run.calls.count {
					importCall(core: core, run: run, item: run.calls[run.next])
				} else {
					importText(core: core, run: run, item: run.texts[run.next - run.calls.count])
				}
				run.next += 1
			}
		}
		if run.next < run.total {
			// Behind whatever else waits for the core (doOnCoreQueue would run it inline from here). A core
			// stopped or restarted in between ends the import: room and message objects belong to the old start.
			coreQueue.async {
				guard self.coreStarts == run.coreStart, let core = CoreContext.shared.mCore else {
					Log.warn("\(HistorySync.TAG) Core restarted during the import (\(run.next)/\(run.total) done), cursors kept, will retry")
					completion(nil)
					return
				}
				self.importChunk(core: core, run: run, completion: completion)
			}
			return
		}
		completion(finishImport(core: core, run: run))
	}

	private func importCall(core: Core, run: ImportRun, item: HistoryCallItem) {
		if item.hasRecording == true || item.hasTranscript == true || item.mine == false || item.transcriptPending == true {
			run.recordingFlags[item.id] = HistoryRecordingStore.Flags(recording: item.hasRecording == true, transcript: item.hasTranscript == true,
																	  notMine: item.mine == false, pending: item.transcriptPending == true)
		}
		guard let remote = HistorySync.remoteCallAddress(core: core, account: run.account, number: item.remoteNumber) else {
			Log.warn("\(HistorySync.TAG) Call [\(item.id)] has no usable remote number, skipped")
			run.result.failed += 1
			return
		}
		let incoming = item.direction == "in"
		let imported = core.importCallLog(
			from: incoming ? remote : run.local,
			to: incoming ? run.local : remote,
			dir: incoming ? .Incoming : .Outgoing,
			duration: max(0, item.duration ?? 0),
			startTime: time_t(item.start),
			connectedTime: time_t(item.answer ?? 0),
			status: HistorySync.callStatus(item.status, incoming: incoming),
			callId: "pbx:" + item.id,
			refKey: item.id,
			matchWindow: HistorySync.callMatchWindow
		)
		if imported != nil {
			run.result.callsImported += 1
		} else {
			run.result.callsDuplicate += 1
		}
	}

	private func importText(core: Core, run: ImportRun, item: HistoryTextItem) {
		if !run.seen.insert(item.id).inserted { return }
		let account = run.account
		let domain = run.local.domain ?? ""
		let incoming = item.direction == "in"
		let mediaUrl = item.media?.url ?? ""
		let isMedia = mediaUrl.hasPrefix("https://") || HistoryApiConfig.isDebugHttp(mediaUrl)
		let text = item.text ?? ""
		if text.isEmpty && !isMedia {
			run.result.textsSkippedMedia += 1
			return
		}
		let room: ChatRoom?
		var sender: Address?
		if let group = item.groupId, !group.isEmpty {
			// only into the bridged group room live group messages use; none (no conference server) = skip
			guard item.groupRoom?.isEmpty == false, account.params?.conferenceFactoryAddress != nil else {
				// kept and asked for again on later syncs, until the room exists or it leaves the window
				run.groupPending[item.id] = item.time
				run.result.textsSkippedGroup += 1
				return
			}
			run.groupPending.removeValue(forKey: item.id)
			room = HistorySync.groupRoom(core: core, account: account, domain: domain, item: item, cache: &run.groupRooms)
			if incoming, let from = item.remoteNumber?.filter({ $0.isNumber }), !from.isEmpty {
				sender = core.interpretUrl(url: "sip:\(from)@\(domain)", applyInternationalPrefix: false)
			}
		} else {
			let number = item.remoteE164?.isEmpty == false ? item.remoteE164 : item.remoteNumber
			room = HistorySync.room(core: core, account: account, number: number, cache: &run.rooms)
		}
		guard let room else {
			Log.warn("\(HistorySync.TAG) Text [\(item.id)] has no usable conversation, skipped")
			run.result.failed += 1
			return
		}
		let imported: ChatMessage?
		if isMedia {
			// a file transfer content with the signed URL: downloaded only when tapped
			let name = item.media?.name?.isEmpty == false ? item.media!.name! : "picture"
			imported = room.importFileMessage(sender: sender, fileUrl: mediaUrl, fileName: name,
											  contentType: item.media?.contentType, fileSize: item.media?.size ?? 0,
											  incoming: incoming, time: time_t(item.time), messageId: item.id,
											  matchWindow: HistorySync.textMatchWindow)
		} else {
			imported = room.importMessageFrom(sender: sender, text: text, incoming: incoming, time: time_t(item.time),
											  messageId: item.id, matchWindow: HistorySync.textMatchWindow)
		}
		if let imported {
			run.result.textsImported += 1
			// the SDK content type is the file transfer XML's: the picture's own type comes from the PBX
			if isMedia, item.media?.contentType?.hasPrefix("image/") == true { run.pictures.append((imported, mediaUrl)) }
			run.touchedRooms.insert(LinphoneUtils.getChatRoomId(room: room))
		} else {
			run.result.textsDuplicate += 1
		}
	}

	/// After the last chunk: pictures, pending groups, cursors, then the lists and badges. Core queue.
	private func finishImport(core: Core, run: ImportRun) -> Result<HistorySyncResult, HistorySyncError> {
		autoDownload(core: core, pictures: run.pictures)
		HistorySync.saveGroupPending(core: core, run.groupPending)
		if let appConfig = core.config {
			appConfig.setString(section: "app", key: HistoryApiConfig.cursorUrlKey, value: run.config.url)
			appConfig.setString(section: "app", key: HistoryApiConfig.callsCursorKey, value: run.callsCursor)
			appConfig.setString(section: "app", key: HistoryApiConfig.textsCursorKey, value: run.textsCursor)
			try? appConfig.sync()
		}

		let chunks = (run.total + HistorySync.importChunk - 1) / HistorySync.importChunk
		Log.info("\(HistorySync.TAG) Imported (batched \(run.batched), \(chunks) chunk(s)): \(run.result.summary)")

		let touched = Array(run.touchedRooms)
		let recordingFlags = run.recordingFlags
		// Every foreground runs a sync that usually brings nothing: rebuilding both lists then costs about a second
		// of core queue time (conversation list) for no change
		guard run.result.callsImported > 0 || run.result.textsImported > 0 || !recordingFlags.isEmpty else {
			return .success(run.result)
		}
		DispatchQueue.main.async {
			HistoryRecordingStore.shared.merge(recordingFlags)
			NotificationCenter.default.post(name: .anHistoryImported, object: nil, userInfo: ["rooms": touched])
			SharedMainViewModel.shared.updateMissedCallsCount()
			SharedMainViewModel.shared.updateUnreadMessagesCount()
		}
		return .success(run.result)
	}

	// MARK: Recordings and transcripts

	static var recordingCacheDir: URL {
		FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("history-recordings", isDirectory: true)
	}

	enum MediaError: Error {
		case notConfigured
		case unauthorized
		case forbidden
		case notFound
		case unsupportedFormat
		case network
	}

	private func config(_ completion: @escaping (HistoryApiConfig?) -> Void) {
		CoreContext.shared.doOnCoreQueue { core in
			completion(HistoryApiConfig.from(core: core))
		}
	}

	private static func check(_ response: URLResponse?, _ error: Error?) -> MediaError? {
		guard error == nil, let http = response as? HTTPURLResponse else { return .network }
		switch http.statusCode {
		case 200, 206: return nil
		case 401: return .unauthorized
		case 403: return .forbidden
		case 404: return .notFound
		default: return .network
		}
	}

	/// Downloads one recording into the caches directory. AVAudioPlayer plays wav, mp3 and mp4/m4a; the PBX
	/// often stores ogg (Opus/Vorbis), which iOS cannot play, so fmt=m4a asks the PBX to convert those to AAC
	/// (other formats come back unchanged). Anything else is still reported as unsupportedFormat.
	/// completion runs on a URLSession queue.
	func recording(id: String, _ completion: @escaping (Result<URL, MediaError>) -> Void) {
		config { config in
			guard let config, let req = config.request([URLQueryItem(name: "action", value: "recording"), URLQueryItem(name: "id", value: id),
														URLQueryItem(name: "fmt", value: "m4a")]) else {
				completion(.failure(.notConfigured))
				return
			}
			self.session.downloadTask(with: req) { tmp, response, error in
				if let err = HistorySync.check(response, error) {
					completion(.failure(err))
					return
				}
				guard let tmp else {
					completion(.failure(.network))
					return
				}
				let mime = ((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
				let ext: String
				if mime.contains("wav") {
					ext = "wav"
				} else if mime.contains("mpeg") || mime.contains("mp3") {
					ext = "mp3"
				} else if mime.contains("mp4") || mime.contains("m4a") || mime.contains("aac") {
					ext = "m4a"
				} else {
					try? FileManager.default.removeItem(at: tmp)
					completion(.failure(.unsupportedFormat))
					return
				}
				let dir = HistorySync.recordingCacheDir
				let safeId = id.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
				let dest = dir.appendingPathComponent(safeId + "." + ext)
				do {
					try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
					try? FileManager.default.removeItem(at: dest)
					try FileManager.default.moveItem(at: tmp, to: dest)
					completion(.success(dest))
				} catch {
					completion(.failure(.network))
				}
			}.resume()
		}
	}

	struct Transcript: Decodable {
		let text: String?
	}

	struct MediaUrl: Decodable {
		let url: String?
	}

	/// A fresh signed download URL for the picture of text [id] (the one stored at import lasts a day).
	/// completion runs on a URLSession queue.
	func mediaUrl(id: String, _ completion: @escaping (String?) -> Void) {
		config { config in
			guard let config, let req = config.request([URLQueryItem(name: "action", value: "media_url"), URLQueryItem(name: "id", value: id)]) else {
				completion(nil)
				return
			}
			self.session.dataTask(with: req) { data, response, error in
				guard HistorySync.check(response, error) == nil, let data,
					  let url = (try? JSONDecoder().decode(MediaUrl.self, from: data))?.url,
					  url.hasPrefix("https://") || HistoryApiConfig.isDebugHttp(url) else {
					completion(nil)
					return
				}
				completion(url)
			}.resume()
		}
	}

	/// completion runs on a URLSession queue.
	func transcript(id: String, _ completion: @escaping (Result<String, MediaError>) -> Void) {
		config { config in
			guard let config, let req = config.request([URLQueryItem(name: "action", value: "transcript"), URLQueryItem(name: "id", value: id)]) else {
				completion(.failure(.notConfigured))
				return
			}
			self.session.dataTask(with: req) { data, response, error in
				if let err = HistorySync.check(response, error) {
					completion(.failure(err))
					return
				}
				guard let data, let decoded = try? JSONDecoder().decode(Transcript.self, from: data),
					  let text = decoded.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
					completion(.failure(.notFound))
					return
				}
				completion(.success(text))
			}.resume()
		}
	}

	static func clearRecordingCache() {
		try? FileManager.default.removeItem(at: recordingCacheDir)
	}
}
