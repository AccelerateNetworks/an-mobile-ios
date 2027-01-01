/*
 * Copyright (c) 2026 Accelerate Networks.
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
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program. If not, see <http://www.gnu.org/licenses/>.
 */

/*
 * Accelerate Networks: "Ring first on", which of the user's devices rings first for their extension.
 *
 * Provisioning sets [app] ring_priority_api_url and [app] ring_priority_api_token (a per-device token, only ever
 * sent in the Authorization header). Without both the feature is off: nothing is shown and no request is made.
 * GET returns the setting and the extension's registered devices, PUT saves it (one value per extension, every
 * device sees it), PUT with action=name tells the server this device's friendly name.
 */

import Foundation
import linphonesw

enum RingPriorityOthersAfter: Equatable {
	case seconds(Int)
	case never

	static let all: [RingPriorityOthersAfter] = [.seconds(5), .seconds(10), .seconds(15), .seconds(20), .never]

	/// Allowlist check on a JSONSerialization value: 5, 10, 15, 20 (integers) or "never".
	static func from(json value: Any?) -> RingPriorityOthersAfter? {
		if let str = value as? String {
			return str == "never" ? .never : nil
		}
		guard let num = value as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else { return nil }
		let dbl = num.doubleValue
		guard dbl == dbl.rounded(), [5.0, 10, 15, 20].contains(dbl) else { return nil }
		return .seconds(Int(dbl))
	}

	var jsonValue: Any {
		switch self {
		case .seconds(let sec): return sec
		case .never: return "never"
		}
	}

	var label: String {
		switch self {
		case .seconds(let sec): return "\(sec) seconds"
		case .never: return "Only if it isn't connected"
		}
	}
}

struct RingPriorityDevice: Equatable {
	let id: String
	let cls: String
	let name: String
	let thisDevice: Bool
	let online: Bool
}

struct RingPriorityState: Equatable {
	var ringFirst: String
	var othersAfter: RingPriorityOthersAfter
	var devices: [RingPriorityDevice]

	/// Parses a GET/PUT answer. Nil when ring_first or others_after is outside the allowlist.
	static func parse(_ data: Data) -> RingPriorityState? {
		guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
		return parse(obj)
	}

	static func parse(_ obj: [String: Any]) -> RingPriorityState? {
		guard let ringFirst = obj["ring_first"] as? String, RingPriorityRules.isValidRingFirst(ringFirst),
			  let othersAfter = RingPriorityOthersAfter.from(json: obj["others_after"]) else { return nil }
		var devices: [RingPriorityDevice] = []
		for item in obj["devices"] as? [Any] ?? [] {
			guard let dev = item as? [String: Any], let id = dev["id"] as? String, !id.isEmpty,
				  let cls = dev["class"] as? String, RingPriorityRules.classes.contains(cls) else { continue }
			devices.append(RingPriorityDevice(
				id: id,
				cls: cls,
				name: dev["name"] as? String ?? "",
				thisDevice: (dev["this_device"] as? NSNumber)?.boolValue ?? false,
				online: (dev["online"] as? NSNumber)?.boolValue ?? true
			))
		}
		return RingPriorityState(ringFirst: ringFirst, othersAfter: othersAfter, devices: devices)
	}
}

struct RingPriorityRow: Equatable {
	let label: String
	let value: String
	let secondary: String
	let section: String // "main" or "more"
}

/// The list and the explanation line, the same rules as the Android and desktop apps.
enum RingPriorityRules {
	static let classes = ["computer", "phone", "tablet", "desk_phone"]
	private static let noun = ["computer": "computer", "phone": "phone", "tablet": "tablet", "desk_phone": "desk phone"]
	private static let fallback = ["computer": "Computer", "phone": "Phone", "tablet": "Tablet", "desk_phone": "Desk phone"]
	private static let anyLabel = ["computer": "Any computer", "phone": "Any phone", "tablet": "Any tablet", "desk_phone": "Any desk phone"]
	static let allLabel = "All my devices at once"
	static let missingLabel = "A device that isn't registered now"
	private static let ringAll = "so all your devices ring at the same time."

	private static let deviceRegex = try! NSRegularExpression(
		pattern: "^device:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$",
		options: [.caseInsensitive]
	)

	static func isValidRingFirst(_ value: String) -> Bool {
		if value == "all" || classes.contains(value) { return true }
		return deviceRegex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil
	}

	static func label(_ dev: RingPriorityDevice) -> String {
		if dev.thisDevice {
			switch dev.cls {
			case "computer": return "This computer"
			case "phone": return "This phone"
			case "tablet": return "This tablet"
			default: return "This device"
			}
		}
		return dev.name.isEmpty ? (fallback[dev.cls] ?? "Device") : dev.name
	}

	private static func valueOf(_ dev: RingPriorityDevice) -> String { "device:" + dev.id }

	private static func matches(_ dev: RingPriorityDevice, _ ringFirst: String) -> Bool {
		valueOf(dev).lowercased() == ringFirst.lowercased()
	}

	static func rows(ringFirst: String, devices: [RingPriorityDevice]) -> [RingPriorityRow] {
		var out = [RingPriorityRow(label: allLabel, value: "all", secondary: "", section: "main")]
		// only the first this_device entry counts as this device
		let thisIndex = devices.firstIndex(where: { $0.thisDevice })
		let this = thisIndex.map { devices[$0] }
		var others = devices.enumerated().filter { $0.offset != thisIndex }.map { $0.element }
		others.sort { lhs, rhs in
			let lc = classes.firstIndex(of: lhs.cls) ?? 99, rc = classes.firstIndex(of: rhs.cls) ?? 99
			if lc != rc { return lc < rc }
			let ll = label(lhs).lowercased(), rl = label(rhs).lowercased()
			if ll != rl { return ll < rl }
			return lhs.id < rhs.id
		}
		for dev in (this.map { [$0] } ?? []) + others {
			out.append(RingPriorityRow(label: label(dev), value: valueOf(dev), secondary: dev.online ? "" : "Not connected", section: "main"))
		}
		if ringFirst.hasPrefix("device:") && !devices.contains(where: { matches($0, ringFirst) }) {
			out.append(RingPriorityRow(label: missingLabel, value: ringFirst, secondary: "", section: "main"))
		}
		for cls in classes where devices.filter({ $0.cls == cls }).count >= 2 || ringFirst == cls {
			out.append(RingPriorityRow(label: anyLabel[cls] ?? cls, value: cls, secondary: "", section: "more"))
		}
		return out
	}

	static func moreExpanded(ringFirst: String) -> Bool { classes.contains(ringFirst) }

	static func delayEnabled(ringFirst: String) -> Bool { ringFirst != "all" }

	private static func join(_ parts: [String]) -> String {
		if parts.count == 1 { return parts[0] }
		return parts.dropLast().joined(separator: ", ") + " and " + parts[parts.count - 1]
	}

	static func explanation(ringFirst: String, othersAfter: RingPriorityOthersAfter, devices: [RingPriorityDevice]) -> String {
		if ringFirst == "all" { return "All your devices ring at the same time." }
		let preferred: [RingPriorityDevice]
		let subject: String
		let plural: Bool
		if ringFirst.hasPrefix("device:") {
			guard let dev = devices.first(where: { matches($0, ringFirst) }) else {
				return "The device you picked isn't registered now, " + ringAll
			}
			preferred = [dev]
			subject = label(dev)
			plural = false
		} else {
			let nounText = noun[ringFirst] ?? ringFirst
			preferred = devices.filter { $0.cls == ringFirst }
			if preferred.isEmpty { return "No \(nounText) is registered now, " + ringAll }
			if preferred.count == 1 {
				subject = (preferred[0].thisDevice ? "This " : "Your ") + nounText
				plural = false
			} else {
				subject = "Your \(nounText)s"
				plural = true
			}
		}
		if !preferred.contains(where: { $0.online }) {
			return "\(subject) \(plural ? "aren't" : "isn't") connected now, " + ringAll
		}
		var remaining = devices
		for dev in preferred {
			if let idx = remaining.firstIndex(of: dev) { remaining.remove(at: idx) }
		}
		let first = "\(subject) \(plural ? "ring" : "rings") first."
		if remaining.isEmpty { return first + " You have no other devices registered now." }
		var parts: [String] = []
		for cls in classes {
			let count = remaining.filter { $0.cls == cls }.count
			if count > 0 { parts.append((noun[cls] ?? cls) + (count > 1 ? "s" : "")) }
		}
		let others = "Your " + join(parts)
		let one = remaining.count == 1
		switch othersAfter {
		case .never:
			return "\(first) \(others) \(one ? "rings" : "ring") only if \(plural ? "they aren't" : "it isn't") connected."
		case .seconds(let sec):
			return "\(first) \(others) \(one ? "joins" : "join") after \(sec) seconds."
		}
	}

	/// The name endpoint: the provisioned URL with action=name added to its query.
	static func nameUrl(_ url: String) -> String {
		url + (url.contains("?") ? "&" : "?") + "action=name"
	}

	/// Whitespace collapsed, at most 40 characters.
	static func normalizeName(_ name: String) -> String {
		String(name.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ").prefix(40))
	}
}

struct RingPriorityConfig: Equatable {
	let url: String
	let token: String

	static let urlKey = "ring_priority_api_url"
	static let tokenKey = "ring_priority_api_token"
	static let nameSentKey = "ring_priority_name_sent"

	/// Must run on the core queue.
	static func from(core: Core) -> RingPriorityConfig? {
		let url = core.config?.getString(section: "app", key: urlKey, defaultString: "") ?? ""
		let token = core.config?.getString(section: "app", key: tokenKey, defaultString: "") ?? ""
		return from(url: url, token: token)
	}

	static func from(url: String, token: String) -> RingPriorityConfig? {
		let url = url.trimmingCharacters(in: .whitespaces)
		let token = token.trimmingCharacters(in: .whitespaces)
		guard let parsed = URL(string: url), let scheme = parsed.scheme?.lowercased(),
			  token.count == 64, token.allSatisfy({ $0.isHexDigit }) else { return nil }
		if scheme == "https" && parsed.host != nil { return RingPriorityConfig(url: url, token: token) }
#if DEBUG
		// plain http only for a local mock server in debug builds
		if scheme == "http", let host = parsed.host, ["127.0.0.1", "localhost"].contains(host) {
			return RingPriorityConfig(url: url, token: token)
		}
#endif
		return nil
	}
}

enum RingPriorityError: Error, Equatable {
	case network
	case http(Int)
	case badAnswer
	case invalidValue

	var saveText: String {
		switch self {
		case .network: return "Couldn't save. Check your connection and try again."
		case .http(400), .invalidValue: return "The server didn't accept this choice."
		case .http(401), .http(403): return "This device isn't allowed to change this setting."
		case .http(409): return "Your administrator set up ringing for this extension, so it can't be changed here."
		case .http(429): return "Too many changes. Try again in a minute."
		case .http(let code): return "Couldn't save (error \(code)). Try again later."
		case .badAnswer: return "Couldn't save: unexpected answer from the server."
		}
	}

	var loadText: String {
		switch self {
		case .network: return "Couldn't load your devices. Check your connection and try again."
		case .http(401), .http(403): return "Couldn't load your devices. This device isn't allowed to see this setting."
		case .http(429): return "Couldn't load your devices. Too many requests, try again in a minute."
		case .http(let code): return "Couldn't load your devices (error \(code))."
		case .badAnswer, .invalidValue: return "Couldn't load your devices: unexpected answer from the server."
		}
	}
}

/// Refuses redirects: the token must only go to the provisioned URL.
private final class RingPriorityNoRedirect: NSObject, URLSessionTaskDelegate {
	func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
					newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
		completionHandler(nil)
	}
}

final class RingPriorityApi {
	let config: RingPriorityConfig
	private let session: URLSession

	static func makeSession(protocolClasses: [AnyClass]? = nil) -> URLSession {
		let conf = URLSessionConfiguration.ephemeral
		conf.timeoutIntervalForRequest = 15
		conf.timeoutIntervalForResource = 30
		conf.requestCachePolicy = .reloadIgnoringLocalCacheData
		conf.httpCookieStorage = nil
		if let protocolClasses { conf.protocolClasses = protocolClasses }
		return URLSession(configuration: conf, delegate: RingPriorityNoRedirect(), delegateQueue: nil)
	}

	private static let shared = makeSession()

	init(config: RingPriorityConfig, session: URLSession? = nil) {
		self.config = config
		self.session = session ?? RingPriorityApi.shared
	}

	private func request(_ urlString: String, method: String, body: [String: Any]?) -> URLRequest? {
		guard let url = URL(string: urlString) else { return nil }
		var req = URLRequest(url: url)
		req.httpMethod = method
		req.setValue("Bearer " + config.token, forHTTPHeaderField: "Authorization")
		req.setValue("application/json", forHTTPHeaderField: "Accept")
		if let body {
			req.setValue("application/json", forHTTPHeaderField: "Content-Type")
			req.httpBody = try? JSONSerialization.data(withJSONObject: body)
		}
		return req
	}

	private static func status(_ response: URLResponse?, _ error: Error?) -> Result<Int, RingPriorityError> {
		if error != nil { return .failure(.network) }
		guard let http = response as? HTTPURLResponse else { return .failure(.network) }
		if (200...299).contains(http.statusCode) { return .success(http.statusCode) }
		return .failure(.http(http.statusCode))
	}

	private func fetchState(_ req: URLRequest?, _ completion: @escaping (Result<RingPriorityState, RingPriorityError>) -> Void) {
		guard let req else { completion(.failure(.badAnswer)); return }
		session.dataTask(with: req) { data, response, error in
			switch RingPriorityApi.status(response, error) {
			case .failure(let err): completion(.failure(err))
			case .success:
				guard let data, let state = RingPriorityState.parse(data) else { completion(.failure(.badAnswer)); return }
				completion(.success(state))
			}
		}.resume()
	}

	/// Completion runs on a URLSession queue, never the main thread.
	func get(_ completion: @escaping (Result<RingPriorityState, RingPriorityError>) -> Void) {
		fetchState(request(config.url, method: "GET", body: nil), completion)
	}

	func put(ringFirst: String, othersAfter: RingPriorityOthersAfter, _ completion: @escaping (Result<RingPriorityState, RingPriorityError>) -> Void) {
		guard RingPriorityRules.isValidRingFirst(ringFirst) else { completion(.failure(.invalidValue)); return }
		fetchState(request(config.url, method: "PUT", body: ["ring_first": ringFirst, "others_after": othersAfter.jsonValue]), completion)
	}

	func putName(id: String, name: String, _ completion: @escaping (Result<Void, RingPriorityError>) -> Void) {
		let clean = RingPriorityRules.normalizeName(name)
		guard !id.isEmpty, !clean.isEmpty,
			  let req = request(RingPriorityRules.nameUrl(config.url), method: "PUT", body: ["id": id, "name": clean]) else {
			completion(.failure(.invalidValue)); return
		}
		session.dataTask(with: req) { _, response, error in
			switch RingPriorityApi.status(response, error) {
			case .failure(let err): completion(.failure(err))
			case .success: completion(.success(()))
			}
		}.resume()
	}
}

/// This device's friendly name. UIDevice.name is a generic "iPhone" since iOS 16 without an entitlement, so the
/// model name from the hardware identifier is used instead.
enum RingPriorityDeviceName {
	private static let models: [String: String] = [
		"iPhone12,1": "iPhone 11", "iPhone12,3": "iPhone 11 Pro", "iPhone12,5": "iPhone 11 Pro Max",
		"iPhone12,8": "iPhone SE", "iPhone13,1": "iPhone 12 mini", "iPhone13,2": "iPhone 12",
		"iPhone13,3": "iPhone 12 Pro", "iPhone13,4": "iPhone 12 Pro Max", "iPhone14,4": "iPhone 13 mini",
		"iPhone14,5": "iPhone 13", "iPhone14,2": "iPhone 13 Pro", "iPhone14,3": "iPhone 13 Pro Max",
		"iPhone14,6": "iPhone SE", "iPhone14,7": "iPhone 14", "iPhone14,8": "iPhone 14 Plus",
		"iPhone15,2": "iPhone 14 Pro", "iPhone15,3": "iPhone 14 Pro Max", "iPhone15,4": "iPhone 15",
		"iPhone15,5": "iPhone 15 Plus", "iPhone16,1": "iPhone 15 Pro", "iPhone16,2": "iPhone 15 Pro Max",
		"iPhone17,1": "iPhone 16 Pro", "iPhone17,2": "iPhone 16 Pro Max", "iPhone17,3": "iPhone 16",
		"iPhone17,4": "iPhone 16 Plus", "iPhone17,5": "iPhone 16e", "iPhone18,1": "iPhone 17 Pro",
		"iPhone18,2": "iPhone 17 Pro Max", "iPhone18,3": "iPhone 17", "iPhone18,4": "iPhone Air",
		"iPad13,18": "iPad", "iPad13,19": "iPad", "iPad14,1": "iPad mini", "iPad14,2": "iPad mini",
		"iPad14,8": "iPad Air", "iPad14,9": "iPad Air", "iPad14,10": "iPad Air", "iPad14,11": "iPad Air",
		"iPad15,7": "iPad", "iPad15,8": "iPad", "iPad16,1": "iPad mini", "iPad16,2": "iPad mini",
		"iPad16,3": "iPad Pro", "iPad16,4": "iPad Pro", "iPad16,5": "iPad Pro", "iPad16,6": "iPad Pro"
	]

	static func name(forMachine machine: String) -> String {
		if let known = models[machine] { return known }
		return machine.hasPrefix("iPad") ? "iPad" : "iPhone"
	}

	static var machine: String {
		if let sim = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"], !sim.isEmpty { return sim }
		var info = utsname()
		uname(&info)
		return withUnsafeBytes(of: &info.machine) { raw in
			String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
		}
	}

	static var current: String { RingPriorityRules.normalizeName(name(forMachine: machine)) }
}

final class RingPriorityService {
	static let shared = RingPriorityService()

	private let lock = NSLock()
	private var nameInFlight = false

	/// Publishes whether Settings shows "Ring first on", then sends this device's name if not sent yet.
	/// Must run on the core queue.
	func updateConfigured(core: Core) {
		let config = RingPriorityConfig.from(core: core)
		let configured = config != nil
		DispatchQueue.main.async {
			if SharedMainViewModel.shared.ringPriorityConfigured != configured {
				SharedMainViewModel.shared.ringPriorityConfigured = configured
			}
		}
		if config != nil { sendNameIfNeeded(core: core) }
	}

	func config(_ completion: @escaping (RingPriorityConfig?) -> Void) {
		CoreContext.shared.doOnCoreQueue { core in
			completion(RingPriorityConfig.from(core: core))
		}
	}

	static func ownInstanceId(core: Core) -> String {
		var own = core.config?.getString(section: "misc", key: "uuid", defaultString: "") ?? ""
		own = own.trimmingCharacters(in: CharacterSet(charactersIn: "<> "))
		if own.lowercased().hasPrefix("urn:uuid:") { own = String(own.dropFirst(9)) }
		return own.lowercased()
	}

	static func nameMarker(id: String, name: String, url: String) -> String { "\(id)|\(name)|\(url)" }

	/// Sends the name once per (id, name, url); a failure is retried at the next start. Must run on the core queue.
	func sendNameIfNeeded(core: Core) {
		guard let config = RingPriorityConfig.from(core: core) else { return }
		let id = RingPriorityService.ownInstanceId(core: core)
		let name = RingPriorityDeviceName.current
		guard !id.isEmpty, !name.isEmpty else { return }
		let marker = RingPriorityService.nameMarker(id: id, name: name, url: config.url)
		if core.config?.getString(section: "app", key: RingPriorityConfig.nameSentKey, defaultString: "") == marker { return }
		lock.lock()
		if nameInFlight { lock.unlock(); return }
		nameInFlight = true
		lock.unlock()
		RingPriorityApi(config: config).putName(id: id, name: name) { result in
			self.lock.lock()
			self.nameInFlight = false
			self.lock.unlock()
			switch result {
			case .success:
				Log.info("[RingPriority] Device name sent")
				CoreContext.shared.doOnCoreQueue { core in
					core.config?.setString(section: "app", key: RingPriorityConfig.nameSentKey, value: marker)
					try? core.config?.sync()
				}
			case .failure(let error):
				Log.warn("[RingPriority] Device name not sent (\(error)), will retry at the next start")
			}
		}
	}
}
