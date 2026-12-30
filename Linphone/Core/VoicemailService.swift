/*
 * Accelerate Networks: voicemail list backed by the PBX voicemail API (app/an_voicemail/api.php).
 *
 * Provisioning sets [app] voicemail_api_url (the API URL for this device's own mailbox) and
 * [app] voicemail_api_token (a per-device token). The token only ever goes in the Authorization header,
 * never in a URL. Read/unread and delete go to the PBX, which updates message waiting on every phone
 * of the extension (desk phones included); the MWI NOTIFY that follows refreshes the list here.
 */

import Foundation
import AVFoundation
import SwiftUI
import linphonesw

extension Notification.Name {
	static let anVoicemailMwiChanged = Notification.Name("anVoicemailMwiChanged")
}

struct VoicemailMessage: Decodable, Identifiable, Equatable {
	let id: String
	let callerName: String
	let callerNumber: String
	let created: Int
	let duration: Int
	var read: Bool
	let transcription: String?
	let hasAudio: Bool

	enum CodingKeys: String, CodingKey {
		case id, created, duration, read, transcription
		case callerName = "caller_name"
		case callerNumber = "caller_number"
		case hasAudio = "has_audio"
	}
}

struct VoicemailListResponse: Decodable {
	let mailbox: String?
	let new: Int
	let saved: Int
	let messages: [VoicemailMessage]
}

struct VoicemailActionResponse: Decodable {
	let ok: Bool?
	let new: Int?
	let saved: Int?
}

enum VoicemailError: Error {
	case notConfigured
	case unauthorized
	case rateLimited
	case http(Int)
	case network
}

struct VoicemailApiConfig: Equatable {
	let url: String
	let token: String

	static let urlKey = "voicemail_api_url"
	static let tokenKey = "voicemail_api_token"

	/// Must run on the core queue.
	static func from(core: Core) -> VoicemailApiConfig? {
		let url = core.config?.getString(section: "app", key: urlKey, defaultString: "") ?? ""
		let token = core.config?.getString(section: "app", key: tokenKey, defaultString: "") ?? ""
		return from(url: url, token: token)
	}

	static func from(url: String, token: String) -> VoicemailApiConfig? {
		let url = url.trimmingCharacters(in: .whitespaces)
		let token = token.trimmingCharacters(in: .whitespaces)
		guard url.lowercased().hasPrefix("https://"), URL(string: url) != nil,
			  token.count == 64, token.allSatisfy({ $0.isHexDigit }) else {
			return nil
		}
		return VoicemailApiConfig(url: url, token: token)
	}

	/// The API URL plus extra query items (action, id); the token is never added here.
	func url(_ items: [URLQueryItem]) -> URL? {
		guard var comps = URLComponents(string: url) else { return nil }
		comps.queryItems = (comps.queryItems ?? []) + items
		return comps.url
	}
}

final class VoicemailService {
	static let shared = VoicemailService()

	private let session: URLSession = {
		let conf = URLSessionConfiguration.ephemeral
		conf.timeoutIntervalForRequest = 20
		conf.timeoutIntervalForResource = 120
		conf.requestCachePolicy = .reloadIgnoringLocalCacheData
		conf.httpCookieStorage = nil
		return URLSession(configuration: conf)
	}()

	/// Publishes whether this device has the voicemail list. Must run on the core queue.
	func updateConfigured(core: Core) {
		let configured = VoicemailApiConfig.from(core: core) != nil
		DispatchQueue.main.async {
			if SharedMainViewModel.shared.voicemailApiConfigured != configured {
				SharedMainViewModel.shared.voicemailApiConfigured = configured
			}
		}
	}

	func config(_ completion: @escaping (VoicemailApiConfig?) -> Void) {
		CoreContext.shared.doOnCoreQueue { core in
			completion(VoicemailApiConfig.from(core: core))
		}
	}

	private func request(_ config: VoicemailApiConfig, query: [URLQueryItem], form: [String: String]? = nil) -> URLRequest? {
		guard let url = config.url(query) else { return nil }
		var req = URLRequest(url: url)
		req.setValue("Bearer " + config.token, forHTTPHeaderField: "Authorization")
		if let form {
			req.httpMethod = "POST"
			req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
			var comps = URLComponents()
			comps.queryItems = form.map { URLQueryItem(name: $0.key, value: $0.value) }
			req.httpBody = comps.percentEncodedQuery?.data(using: .utf8)
		}
		return req
	}

	private static func check(_ response: URLResponse?, _ error: Error?) -> VoicemailError? {
		if error != nil { return .network }
		guard let http = response as? HTTPURLResponse else { return .network }
		switch http.statusCode {
		case 200, 206: return nil
		case 401: return .unauthorized
		case 429: return .rateLimited
		default: return .http(http.statusCode)
		}
	}

	func list(_ completion: @escaping (Result<VoicemailListResponse, VoicemailError>) -> Void) {
		config { config in
			guard let config, let req = self.request(config, query: [URLQueryItem(name: "action", value: "list")]) else {
				completion(.failure(.notConfigured)); return
			}
			self.session.dataTask(with: req) { data, response, error in
				if let err = VoicemailService.check(response, error) { completion(.failure(err)); return }
				guard let data, let decoded = try? JSONDecoder().decode(VoicemailListResponse.self, from: data) else {
					completion(.failure(.network)); return
				}
				completion(.success(decoded))
			}.resume()
		}
	}

	func post(action: String, id: String, extra: [String: String] = [:], _ completion: @escaping (Result<VoicemailActionResponse, VoicemailError>) -> Void) {
		config { config in
			var form = extra
			form["action"] = action
			form["id"] = id
			guard let config, let req = self.request(config, query: [], form: form) else {
				completion(.failure(.notConfigured)); return
			}
			self.session.dataTask(with: req) { data, response, error in
				if let err = VoicemailService.check(response, error) { completion(.failure(err)); return }
				let decoded = data.flatMap { try? JSONDecoder().decode(VoicemailActionResponse.self, from: $0) }
				completion(.success(decoded ?? VoicemailActionResponse(ok: true, new: nil, saved: nil)))
			}.resume()
		}
	}

	static var cacheDir: URL {
		FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("voicemail", isDirectory: true)
	}

	/// Downloads the audio of one message into the caches directory (removed when the list closes).
	func audio(id: String, _ completion: @escaping (Result<URL, VoicemailError>) -> Void) {
		config { config in
			guard let config, let req = self.request(config, query: [URLQueryItem(name: "action", value: "audio"), URLQueryItem(name: "id", value: id)]) else {
				completion(.failure(.notConfigured)); return
			}
			self.session.downloadTask(with: req) { tmp, response, error in
				if let err = VoicemailService.check(response, error) { completion(.failure(err)); return }
				guard let tmp else { completion(.failure(.network)); return }
				let mime = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") ?? ""
				let ext = mime.contains("wav") ? "wav" : "mp3"
				let dir = VoicemailService.cacheDir
				let dest = dir.appendingPathComponent(id + "." + ext)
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

	static func clearCache() {
		try? FileManager.default.removeItem(at: cacheDir)
	}
}

final class VoicemailListViewModel: NSObject, ObservableObject, AVAudioPlayerDelegate {
	@Published var messages: [VoicemailMessage] = []
	@Published var displayNames: [String: String] = [:]
	@Published var loading = false
	@Published var errorText: String?
	@Published var expandedId: String?
	@Published var playingId: String?
	@Published var loadingAudioId: String?
	@Published var progress: Double = 0

	private var player: AVAudioPlayer?
	private var progressTimer: Timer?
	private var mwiObserver: NSObjectProtocol?

	override init() {
		super.init()
		mwiObserver = NotificationCenter.default.addObserver(forName: .anVoicemailMwiChanged, object: nil, queue: .main) { [weak self] _ in
			self?.refresh()
		}
	}

	deinit {
		if let mwiObserver { NotificationCenter.default.removeObserver(mwiObserver) }
	}

	private static func text(for error: VoicemailError) -> String {
		switch error {
		case .unauthorized: return String(localized: "voicemail_error_unauthorized")
		case .rateLimited: return String(localized: "voicemail_error_rate_limited")
		case .notConfigured: return String(localized: "voicemail_error_not_configured")
		default: return String(localized: "voicemail_error_network")
		}
	}

	func refresh() {
		loading = true
		VoicemailService.shared.list { result in
			DispatchQueue.main.async {
				self.loading = false
				switch result {
				case .success(let list):
					self.errorText = nil
					self.messages = list.messages
					self.publishNewCount(list.new)
					self.resolveNames(list.messages)
				case .failure(let error):
					self.errorText = VoicemailListViewModel.text(for: error)
				}
			}
		}
	}

	private func publishNewCount(_ count: Int?) {
		guard let count else { return }
		withAnimation {
			SharedMainViewModel.shared.waitingMessageCount = count
			SharedMainViewModel.shared.voicemailNewCount = count
		}
	}

	private func resolveNames(_ messages: [VoicemailMessage]) {
		let numbers = Set(messages.map { $0.callerNumber }.filter { !$0.isEmpty })
		CoreContext.shared.doOnCoreQueue { core in
			var names: [String: String] = [:]
			for number in numbers {
				if let address = core.interpretUrl(url: number, applyInternationalPrefix: true),
				   let friend = ContactsManager.shared.getFriendWithAddress(address: address),
				   let name = friend.name, !name.isEmpty {
					names[number] = name
				}
			}
			DispatchQueue.main.async {
				self.displayNames = names
			}
		}
	}

	func title(_ message: VoicemailMessage) -> String {
		if let name = displayNames[message.callerNumber] { return name }
		let name = message.callerName.trimmingCharacters(in: .whitespaces)
		if !name.isEmpty && name != message.callerNumber { return name }
		return message.callerNumber.isEmpty ? String(localized: "voicemail_unknown_caller") : message.callerNumber
	}

	func subtitle(_ message: VoicemailMessage) -> String {
		let date = Date(timeIntervalSince1970: TimeInterval(message.created))
		let when = Date().timeIntervalSince(date) < 7 * 24 * 3600
			? VoicemailListViewModel.relativeFormatter.localizedString(for: date, relativeTo: Date())
			: VoicemailListViewModel.dateFormatter.string(from: date)
		return when + " · " + VoicemailListViewModel.duration(message.duration)
	}

	// built once: a formatter per row and per redraw (the progress bar redraws the list 5 times a second) is slow
	private static let relativeFormatter: RelativeDateTimeFormatter = {
		let formatter = RelativeDateTimeFormatter()
		formatter.unitsStyle = .short
		return formatter
	}()
	private static let dateFormatter: DateFormatter = {
		let formatter = DateFormatter()
		formatter.dateStyle = .medium
		formatter.timeStyle = .short
		return formatter
	}()

	static func duration(_ seconds: Int) -> String {
		String(format: "%d:%02d", seconds / 60, seconds % 60)
	}

	func toggleExpanded(_ message: VoicemailMessage) {
		withAnimation {
			expandedId = expandedId == message.id ? nil : message.id
		}
	}

	func togglePlay(_ message: VoicemailMessage) {
		if playingId == message.id, let player {
			if player.isPlaying {
				player.pause()
				stopProgress()
			} else {
				player.play()
				startProgress()
			}
			objectWillChange.send()
			return
		}
		stopPlayback()
		loadingAudioId = message.id
		VoicemailService.shared.audio(id: message.id) { result in
			switch result {
			case .success(let url):
				// Activating the audio session and opening the file can block for a moment (another app's audio,
				// a Bluetooth route): never on the main thread, the list must keep scrolling
				VoicemailListViewModel.audioQueue.async {
					let player: AVAudioPlayer?
					do {
						try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
						try AVAudioSession.sharedInstance().setActive(true)
						player = try AVAudioPlayer(contentsOf: url)
						player?.prepareToPlay()
					} catch {
						player = nil
					}
					DispatchQueue.main.async {
						// another message was tapped, or the list closed, meanwhile
						guard self.loadingAudioId == message.id else {
							if self.player == nil && self.loadingAudioId == nil && !TelecomManager.shared.callInProgress {
								VoicemailListViewModel.audioQueue.async {
									try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
								}
							}
							return
						}
						self.loadingAudioId = nil
						guard let player else {
							self.errorText = String(localized: "voicemail_error_audio")
							return
						}
						player.delegate = self
						player.play()
						self.player = player
						self.playingId = message.id
						self.progress = 0
						self.startProgress()
						if !message.read {
							self.setRead(message, read: true)
						}
					}
				}
			case .failure(let error):
				DispatchQueue.main.async {
					guard self.loadingAudioId == message.id else { return }
					self.loadingAudioId = nil
					self.errorText = VoicemailListViewModel.text(for: error)
				}
			}
		}
	}

	/// Audio session changes and player setup, in order, off the main thread
	private static let audioQueue = DispatchQueue(label: "com.acceleratenetworks.voicemail.audio", qos: .userInitiated)

	var isPlaying: Bool { player?.isPlaying ?? false }

	private func startProgress() {
		progressTimer?.invalidate()
		progressTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
			guard let self, let player = self.player, player.duration > 0 else { return }
			self.progress = player.currentTime / player.duration
		}
	}

	private func stopProgress() {
		progressTimer?.invalidate()
		progressTimer = nil
	}

	func stopPlayback() {
		stopProgress()
		player?.stop()
		player = nil
		playingId = nil
		loadingAudioId = nil
		progress = 0
	}

	func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
		DispatchQueue.main.async {
			self.stopProgress()
			self.progress = 1
			self.objectWillChange.send()
		}
	}

	func setRead(_ message: VoicemailMessage, read: Bool) {
		if let i = messages.firstIndex(where: { $0.id == message.id }) {
			messages[i].read = read
		}
		VoicemailService.shared.post(action: "mark", id: message.id, extra: ["read": read ? "1" : "0"]) { result in
			DispatchQueue.main.async {
				switch result {
				case .success(let resp):
					self.publishNewCount(resp.new)
				case .failure(let error):
					if let i = self.messages.firstIndex(where: { $0.id == message.id }) {
						self.messages[i].read = !read
					}
					self.errorText = VoicemailListViewModel.text(for: error)
				}
			}
		}
	}

	func delete(_ message: VoicemailMessage) {
		if playingId == message.id { stopPlayback() }
		VoicemailService.shared.post(action: "delete", id: message.id) { result in
			DispatchQueue.main.async {
				switch result {
				case .success(let resp):
					withAnimation {
						self.messages.removeAll { $0.id == message.id }
					}
					self.publishNewCount(resp.new)
				case .failure(let error):
					self.errorText = VoicemailListViewModel.text(for: error)
				}
			}
		}
	}

	func callBack(_ message: VoicemailMessage) {
		let number = message.callerNumber
		guard !number.isEmpty else { return }
		CoreContext.shared.doOnCoreQueue { core in
			if let address = core.interpretUrl(url: number, applyInternationalPrefix: true) {
				TelecomManager.shared.doCallOrJoinConf(address: address)
			}
		}
	}

	func close() {
		stopPlayback()
		// Never deactivate the session under a call, it would cut the call audio
		if !TelecomManager.shared.callInProgress {
			VoicemailListViewModel.audioQueue.async {
				try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
			}
		}
		VoicemailService.clearCache()
	}
}
