/*
* Copyright (c) 2010-2023 Belledonne Communications SARL.
*
* This file is part of linphone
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
// swiftlint:disable line_length

// Singleton instance that logs both info from the App and from the core, using the core log level. ([app] log_level parameter in linphonerc-factory-app

import UIKit
import os
import linphonesw
import linphone
#if USE_CRASHLYTICS
import Firebase
#endif

class Log: LoggingServiceDelegate {
	
	static let instance = Log()
		
	var debugEnabled = true // Todo : bind to app parameters
	var service = LoggingService.Instance
	
	let appGroupName: String = {
		Bundle.main.object(forInfoDictionaryKey: "APP_GROUP_NAME") as? String
		?? {
			fatalError("APP_GROUP_NAME not defined in Info.plist")
		}()
	}()

	private init() {
		service.domain = Bundle.main.bundleIdentifier!
		Core.setLogCollectionPath(path: Factory.Instance.getDataDir(context: UnsafeMutablePointer<Int8>(mutating: (self.appGroupName as NSString).utf8String)))
		Core.enableLogCollection(state: LogCollectionState.Enabled)
		setMask()
		LoggingService.Instance.addDelegate(delegate: self)
		
	}
	
	func setMask() {
		if debugEnabled {
			LoggingService.Instance.logLevelMask = UInt(LogLevel.Fatal.rawValue + LogLevel.Error.rawValue + LogLevel.Warning.rawValue + LogLevel.Message.rawValue + LogLevel.Trace.rawValue + LogLevel.Debug.rawValue)
		} else {
			LoggingService.Instance.logLevelMask = UInt(LogLevel.Fatal.rawValue +  LogLevel.Error.rawValue +  LogLevel.Warning.rawValue)
		}
	}
	
	let levelToStrings: [Int: String] =
		[LogLevel.Debug.rawValue: "Debug"
		 , LogLevel.Trace.rawValue: "Trace"
		 , LogLevel.Message.rawValue: "Message"
		 , LogLevel.Warning.rawValue: "Warning"
		 , LogLevel.Error.rawValue: "Error"
		 , LogLevel.Fatal.rawValue: "Fatal"]
	
	let levelToOSleLogLevel: [Int: OSLogType] =
		[LogLevel.Debug.rawValue: .debug,
		 LogLevel.Trace.rawValue: .info,
		 LogLevel.Message.rawValue: .info,
		 LogLevel.Warning.rawValue: .error,
		 LogLevel.Error.rawValue: .error,
		 LogLevel.Fatal.rawValue: .fault]
	
	public class func debug(_ message: String) {
		instance.service.debug(message: message)
	}
	public class func info(_ message: String) {
		instance.service.message(message: message)
	}
	public class func warn(_ message: String) {
		instance.service.warning(message: message)
	}
	public class func error(_ message: String) {
		instance.service.error(message: message)
	}
	public class func fatal(_ message: String) {
		instance.service.fatal(message: message)
	}
	
	// RFC 8599 pn-prid value: up to the next URI/header delimiter
	private static let pnPridRegex = try? NSRegularExpression(pattern: "(pn-prid=)([^;>\\s\"',]+)", options: [.caseInsensitive])
	private static let longHexRegex = try? NSRegularExpression(pattern: "([0-9A-Fa-f]{8})[0-9A-Fa-f]+", options: [])

	/// Shortens APNs tokens inside pn-prid parameters to their first 8 hex digits, keeping the
	/// service tags (":remote", ":voip") so a malformed binding (#54) is still visible (#39).
	/// liblinphone logs whole REGISTERs, and every log line goes to os_log as public and to
	/// Crashlytics. The log file liblinphone writes for "Send logs" is not affected.
	static func redactPushTokens(_ message: String) -> String {
		guard message.range(of: "pn-prid", options: .caseInsensitive) != nil,
			  let pnPridRegex = pnPridRegex, let longHexRegex = longHexRegex else {
			return message
		}
		let nsMessage = message as NSString
		var result = ""
		var cursor = 0
		for match in pnPridRegex.matches(in: message, range: NSRange(location: 0, length: nsMessage.length)) {
			let valueRange = match.range(at: 2)
			result += nsMessage.substring(with: NSRange(location: cursor, length: valueRange.location - cursor))
			let value = nsMessage.substring(with: valueRange)
			result += longHexRegex.stringByReplacingMatches(
				in: value, range: NSRange(location: 0, length: (value as NSString).length), withTemplate: "$1...")
			cursor = valueRange.location + valueRange.length
		}
		result += nsMessage.substring(from: cursor)
		return result
	}

	private func output(_ message: String, _ level: Int, _ domain: String = Bundle.main.bundleIdentifier!) {
		let log = "[\(domain)][\(levelToStrings[level] ?? "Unkown")] \(Log.redactPushTokens(message))\n"
		if #available(iOS 10.0, *) {
			os_log("%{public}@", type: levelToOSleLogLevel[level] ?? .info, log)
		} else {
			NSLog(log)
		}
#if USE_CRASHLYTICS
		// Crashlytics writes each line to its log file before returning (about 1 ms). Most lines come from
		// liblinphone on the core queue, so writing them there held the core back (half of a big history import).
		// One serial queue keeps the order.
		Log.crashlyticsQueue.async {
			if FirebaseApp.app() != nil {
				Crashlytics.crashlytics().log(log)
			}
		}
#endif
	}

#if USE_CRASHLYTICS
	private static let crashlyticsQueue: DispatchQueue = {
		let queue = DispatchQueue(label: "org.linphone.log.crashlytics", qos: .utility)
		queue.setSpecific(key: crashlyticsQueueKey, value: ())
		return queue
	}()
	private static let crashlyticsQueueKey = DispatchSpecificKey<Void>()
	private static var previousExceptionHandler: (@convention(c) (NSException) -> Void)?

	/// Waits, at most `timeout`, until the lines already queued for the crash report are written. Does nothing on
	/// that queue itself. Never touches the core queue.
	static func flushCrashBreadcrumbs(timeout: TimeInterval = 1) {
		guard DispatchQueue.getSpecific(key: crashlyticsQueueKey) == nil else { return }
		let written = DispatchSemaphore(value: 0)
		crashlyticsQueue.async { written.signal() }
		_ = written.wait(timeout: .now() + timeout)
	}

	/// Call once, after the crash reporter is set up: an uncaught exception first writes the breadcrumbs still
	/// queued (they used to be lost with the crash, since they are written on their own queue), then goes on to the
	/// handler installed before, the crash reporter's. Crashes by signal (Swift traps, bad memory access) cannot run
	/// code safely and still lose the lines queued at that moment.
	static func installCrashBreadcrumbFlush() {
		guard previousExceptionHandler == nil else { return }
		previousExceptionHandler = NSGetUncaughtExceptionHandler()
		NSSetUncaughtExceptionHandler { exception in
			Log.flushCrashBreadcrumbs()
			Log.previousExceptionHandler?(exception)
		}
	}
#endif
		
	func onLogMessageWritten(logService: LoggingService, domain: String, level: LogLevel, message: String) {
		Log.lineObserverLock.lock()
		let observer = Log.lineObserver
		Log.lineObserverLock.unlock()
		observer?(message)
		output(message, level.rawValue, domain)
	}

	private static let lineObserverLock = NSLock()
	private static var lineObserver: ((String) -> Void)?

	/// Hands every log line, the SDK's included, to `observer` until it is set to nil; the background stop follows its
	/// unsubscribes this way. The observer runs on the thread that logs and must not log itself.
	static func setLineObserver(_ observer: ((String) -> Void)?) {
		lineObserverLock.lock()
		lineObserver = observer
		lineObserverLock.unlock()
	}

	public class func stackTrace() {
		Thread.callStackSymbols.forEach { print($0) }
	}
	
	// Debug
	public class func cdlog(_ message: String) {
		info("cdes>\(message)")
	}
	public class func bmlog(_ message: String) {
		info("bmar>\(message)")
	}
	public class func qelog(_ message: String) {
		info("qarg>\(message)")
	}
		
}

/// Validates RFC 8599 `pn-prid` strings registered with Flexisip (#54).
/// Catches malformed bindings such as `<voip>:voip&<remote>` (missing `:remote` service tag)
/// that Flexisip accepts with 200 OK but later rejects when sending push notifications.
enum PushPridValidationResult: Equatable {
	case valid
	case malformed(reason: String, remoteHealEligible: Bool)
	case incomplete(missingServices: [String])

	var isValid: Bool {
		if case .valid = self { return true }
		return false
	}

	/// True only when re-applying the APNs remote token can plausibly repair this failure.
	/// Missing VoIP-only bindings cannot be fixed by re-applying the remote token.
	var isRemoteHealEligible: Bool {
		switch self {
		case .valid:
			return false
		case .malformed(_, let remoteHealEligible):
			return remoteHealEligible
		case .incomplete(let missing):
			return missing.contains("remote")
		}
	}

	var failureDescription: String? {
		switch self {
		case .valid:
			return nil
		case .malformed(let reason, _):
			return "malformed pn-prid (\(reason))"
		case .incomplete(let missing):
			return "incomplete pn-prid (missing service tags: \(missing.joined(separator: ", ")))"
		}
	}
}

enum PushPridValidator {
	private static let allowedServices: Set<String> = ["voip", "remote"]
	private static let minHexTokenLength = 32

	static func validate(
		_ prid: String?,
		requireVoip: Bool = false,
		requireRemote: Bool = false
	) -> PushPridValidationResult {
		guard let raw = prid?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
			return .malformed(reason: "empty pn-prid", remoteHealEligible: requireRemote)
		}

		let rawSegments = raw.split(separator: "&", omittingEmptySubsequences: false)
		let segmentCount = rawSegments.count
		var seenServices: Set<String> = []

		for (idx, segmentSub) in rawSegments.enumerated() {
			let segment = String(segmentSub)
			if segment.isEmpty {
				return .malformed(
					reason: "empty segment at index \(idx) of \(segmentCount)",
					remoteHealEligible: requireRemote
				)
			}
			let parts = segment.split(separator: ":", omittingEmptySubsequences: false)
			guard parts.count == 2 else {
				return .malformed(
					reason: "segment \(idx) of \(segmentCount) missing ':service' tag (len=\(segment.count))",
					remoteHealEligible: requireRemote
				)
			}
			let token = String(parts[0])
			let service = String(parts[1])
			guard allowedServices.contains(service) else {
				// Never echo raw unknown tag text — a malformed `<hex>:<hex>` would leak a token.
				return .malformed(
					reason: "segment \(idx) of \(segmentCount) has unknown service tag (tagLen=\(service.count), tokenLen=\(token.count))",
					remoteHealEligible: false
				)
			}
			guard isValidHexToken(token) else {
				return .malformed(
					reason: "segment \(idx) of \(segmentCount) has invalid hex token for ':\(service)' (tokenLen=\(token.count))",
					remoteHealEligible: service == "remote"
				)
			}
			if !seenServices.insert(service).inserted {
				return .malformed(
					reason: "duplicate ':\(service)' service tag (segments=\(segmentCount))",
					remoteHealEligible: service == "remote"
				)
			}
		}

		var missing: [String] = []
		if requireVoip && !seenServices.contains("voip") {
			missing.append("voip")
		}
		if requireRemote && !seenServices.contains("remote") {
			missing.append("remote")
		}
		if !missing.isEmpty {
			return .incomplete(missingServices: missing)
		}
		return .valid
	}

	/// Safely redacts an arbitrary (possibly malformed, whitespace/comma/quote-containing)
	/// `pn-prid` string for logging. Only valid hex tokens get 4...4 prefix/suffix previews,
	/// and only exact allowlisted service tags (`voip`, `remote`) are echoed verbatim.
	static func redactForLog(_ prid: String?) -> String {
		guard let raw = prid else {
			return "pn-prid=<nil>"
		}
		if raw.isEmpty {
			return "pn-prid=<empty>"
		}
		let redactedSegments = raw.split(separator: "&", omittingEmptySubsequences: false).map { segSub -> String in
			let seg = String(segSub)
			if seg.isEmpty {
				return "<empty>"
			}
			if let colonIdx = seg.firstIndex(of: ":") {
				let tokenPart = String(seg[..<colonIdx])
				let tagPart = String(seg[seg.index(after: colonIdx)...])
				let redactedToken = redactTokenPart(tokenPart)
				let redactedTag = allowedServices.contains(tagPart) ? tagPart : "<tag:len=\(tagPart.count)>"
				return "\(redactedToken):\(redactedTag)"
			} else {
				return redactTokenPart(seg)
			}
		}
		return "pn-prid=\(redactedSegments.joined(separator: "&"))"
	}

	private static func redactTokenPart(_ token: String) -> String {
		if token.count >= 12 && isStrictHex(token) {
			return "\(token.prefix(4))...\(token.suffix(4))(len=\(token.count))"
		}
		return "<redacted:len=\(token.count)>"
	}

	private static func isValidHexToken(_ token: String) -> Bool {
		guard token.count >= minHexTokenLength, token.count % 2 == 0 else { return false }
		return isStrictHex(token)
	}

	private static func isStrictHex(_ token: String) -> Bool {
		guard !token.isEmpty else { return false }
		for scalar in token.unicodeScalars {
			let v = scalar.value
			let isDigit = (0x30...0x39).contains(v)
			let isUpperHex = (0x41...0x46).contains(v)
			let isLowerHex = (0x61...0x66).contains(v)
			if !isDigit && !isUpperHex && !isLowerHex {
				return false
			}
		}
		return true
	}
}

enum PushPridRemediationAction: Equatable {
	case none
	case logOnly(reason: String, forwardedInCycle: Bool)
	case logHealDidNotClear(reason: String, forwardedInCycle: Bool)
	case reapplyRemoteTokenAndRefresh(token: String, reason: String, forwardedInCycle: Bool)
}

/// Core-queue state machine for bounded self-healing and diagnostics when a registration
/// reaches `.Ok` with a malformed or incomplete `pn-prid` (#54).
final class PushPridHealCoordinator {
	private var coreStartCycle = 0
	private var lastKnownRemoteToken: String?
	private var forwardedInCurrentCycle = false
	private var attemptedAccountsInCycle: Set<String> = []
	private var loggedKeys: Set<String> = []
	private var loggedUnhealedKeys: Set<String> = []

	func beginCoreStartCycle() {
		coreStartCycle += 1
		forwardedInCurrentCycle = false
		attemptedAccountsInCycle.removeAll()
		loggedKeys.removeAll()
		loggedUnhealedKeys.removeAll()
	}

	func recordRemoteTokenForwarded(_ rawToken: String) {
		var cleaned = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
		if cleaned.lowercased().hasSuffix(":remote") {
			cleaned = String(cleaned.dropLast(":remote".count))
		}
		guard !cleaned.isEmpty else { return }
		lastKnownRemoteToken = cleaned
		forwardedInCurrentCycle = true
	}

	func evaluate(
		accountKey: String,
		prid: String?,
		voipAllowed: Bool,
		remoteAllowed: Bool,
		pushEnabled: Bool = true,
		hasAnyKnownToken: Bool = true
	) -> PushPridRemediationAction {
		guard pushEnabled && (voipAllowed || remoteAllowed) else {
			return .none
		}

		// Cold-start window: before APNs/PushKit delivers any token, liblinphone legitimately
		// registers without push parameters; avoid false alarms and pointless extra REGISTERs.
		let trimmedPrid = prid?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
		if trimmedPrid.isEmpty && !hasAnyKnownToken && lastKnownRemoteToken == nil {
			return .none
		}

		let result = PushPridValidator.validate(
			prid,
			requireVoip: voipAllowed,
			requireRemote: remoteAllowed
		)
		guard let reason = result.failureDescription else {
			return .none
		}

		let accountCycleKey = "\(coreStartCycle)|\(accountKey)"
		let dedupeKey = "\(accountCycleKey)|\(prid ?? "<nil>")"

		if result.isRemoteHealEligible,
		   let token = lastKnownRemoteToken, !token.isEmpty {
			if !attemptedAccountsInCycle.contains(accountCycleKey) {
				attemptedAccountsInCycle.insert(accountCycleKey)
				loggedKeys.insert(dedupeKey)
				return .reapplyRemoteTokenAndRefresh(
					token: token,
					reason: reason,
					forwardedInCycle: forwardedInCurrentCycle
				)
			}
			if !loggedUnhealedKeys.contains(dedupeKey) {
				loggedUnhealedKeys.insert(dedupeKey)
				return .logHealDidNotClear(reason: reason, forwardedInCycle: forwardedInCurrentCycle)
			}
			return .none
		}

		if !loggedKeys.contains(dedupeKey) {
			loggedKeys.insert(dedupeKey)
			return .logOnly(reason: reason, forwardedInCycle: forwardedInCurrentCycle)
		}
		return .none
	}
}

// swiftlint:enable line_length
