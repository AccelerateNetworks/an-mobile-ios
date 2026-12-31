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

import BackgroundTasks
import Foundation
import Network
import UIKit
import linphonesw

/// When the app may send its debug logs on its own. Mirrors Android's `AutoLogUploadPolicy.kt`.
///
/// Provisioning turns it on with [app] auto_log_upload=1 and points misc/log_collection_upload_server_url at our
/// own server; the user can turn it off in Settings > Advanced (a separate key, so a provisioning refresh never
/// turns it back on). Logs never go to the upstream public file server.
enum AutoLogUploadPolicy {
	/// Raw size of the log files
	static let smallLogBytes: Int64 = 2 * 1024 * 1024
	/// Each of the two rotating log files; the upload is at most twice this
	static let maxLogFileBytes = 5 * 1024 * 1024
	/// The daily upload is skipped if one succeeded within this window
	static let dailyRecentEnough: TimeInterval = 20 * 3600

	static func isEnabled(provisioned: Bool, userDisabled: Bool, serverUrl: String?) -> Bool {
		return provisioned && !userDisabled && isOwnServer(serverUrl)
	}

	/// Logs only go over https, and never to the upstream server.
	static func isOwnServer(_ serverUrl: String?) -> Bool {
		guard let host = host(serverUrl), isHttps(serverUrl) else { return false }
		return !isUpstreamHost(host)
	}

	private static func isHttps(_ serverUrl: String?) -> Bool {
		let trimmed = (serverUrl ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
		return URL(string: trimmed)?.scheme?.lowercased() == "https"
	}

	/// True for the upstream public file server that stock Linphone configs send logs to.
	static func isUpstreamServer(_ serverUrl: String?) -> Bool {
		guard let host = host(serverUrl) else { return false }
		return isUpstreamHost(host)
	}

	/// Large logs wait for Wi-Fi (a network that is neither expensive nor constrained); small ones go on any network.
	static func mayUploadNow(unmetered: Bool, logBytes: Int64) -> Bool {
		return unmetered || logBytes < smallLogBytes
	}

	static func isDailyUploadDue(lastSuccess: TimeInterval, now: TimeInterval) -> Bool {
		return lastSuccess <= 0 || now < lastSuccess || now - lastSuccess >= dailyRecentEnough
	}

	/// First wait after a failed automatic upload; it doubles with each further failure
	static let firstBackoff: TimeInterval = 15 * 60
	static let maxBackoff: TimeInterval = 6 * 3600

	/// How long automatic uploads wait after `failures` failures in a row
	static func backoff(failures: Int) -> TimeInterval {
		guard failures > 0 else { return 0 }
		let doublings = min(failures - 1, 16)
		return min(firstBackoff * pow(2, Double(doublings)), maxBackoff)
	}

	/// True while automatic uploads should wait after failures. A clock moved back ends the wait.
	static func isBackingOff(failures: Int, lastFailure: TimeInterval, now: TimeInterval) -> Bool {
		guard failures > 0, lastFailure > 0, now >= lastFailure else { return false }
		return now - lastFailure < backoff(failures: failures)
	}

	private static func isUpstreamHost(_ host: String) -> Bool {
		var h = host.lowercased()
		while h.hasSuffix(".") { h.removeLast() }
		return h == "linphone.org" || h.hasSuffix(".linphone.org")
	}

	private static func host(_ serverUrl: String?) -> String? {
		let trimmed = (serverUrl ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
		guard !trimmed.isEmpty, let url = URL(string: trimmed),
			  let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
			  let host = url.host, !host.isEmpty else { return nil }
		return host
	}
}

/// Keeps automatic log uploads away from calls. Mirrors Android's `AutoLogUploadDeferral.kt`. An upload waits:
/// - while any call exists (ringing, early media, outgoing, connected, paused...);
/// - `callSettle` after the last call ended;
/// - `wakeQuiet` after the app woke up: app launch, Core start, a VoIP push, or the process coming back from a
///   suspension (seen as our timer running `lateTimer` or more after its time), because an incoming call's INVITE
///   follows its push by a few seconds, and the push may start the Core before the call exists.
///
/// A held upload is kept (reasons merged, "call ended + daily") and runs once allowed, through `onDue`, or goes
/// with the next upload that starts (`takePending`). It is never dropped: when the timer cannot run (the app is
/// suspended, the Core is off) it stays parked until the next wake times it again.
///
/// Not thread safe: use from the core queue only. `clock` must keep counting while the phone sleeps
/// (`AutoLogUploadDeferral.continuousNow`).
final class AutoLogUploadDeferral {
	enum Wake: String {
		case appLaunch = "app launch"
		case coreStart = "core start"
		case push = "push"
		/// Our timer ran far later than asked: the app was suspended or the phone slept, something just woke it
		case lateTimer = "late timer"
	}

	enum Wait: Equatable {
		case now
		/// A call exists: wait for the last one to end
		case forCalls
		case seconds(TimeInterval)
	}

	static let wakeQuiet: TimeInterval = 30
	static let callSettle: TimeInterval = 30
	static let lateTimer: TimeInterval = 5
	/// The daily background task asks this long after it starts, so a push that arrives with it reaches the Core first
	static let ownStartDelay: TimeInterval = 3

	/// Seconds on a clock that keeps counting while the phone sleeps (CLOCK_MONOTONIC on Darwin)
	static func continuousNow() -> TimeInterval {
		return TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1_000_000_000
	}

	/// Runs `task` after a delay; returns what cancels it.
	typealias Scheduler = (_ delay: TimeInterval, _ task: @escaping () -> Void) -> (() -> Void)

	/// The timer ran on time and something is pending: ask for the upload again (the gate is asked from scratch).
	var onDue: (() -> Void)?
	/// The pending reason changed (nil = nothing pending), to keep it across a restart of the app.
	var onPendingChanged: ((String?) -> Void)?

	private let clock: () -> TimeInterval
	private let schedule: Scheduler
	private let callCount: () -> Int
	private let log: (String) -> Void

	private var lastStartWake: TimeInterval?
	private var lastPushWake: TimeInterval?
	private var lastCallEnd: TimeInterval?
	private(set) var pendingReason: String?
	private var cancelTimer: (() -> Void)?
	private var dueAt: TimeInterval = 0

	init(clock: @escaping () -> TimeInterval, schedule: @escaping Scheduler, callCount: @escaping () -> Int,
		 log: @escaping (String) -> Void = { _ in }) {
		self.clock = clock
		self.schedule = schedule
		self.callCount = callCount
		self.log = log
	}

	var isPending: Bool { pendingReason != nil }
	var isTimerArmed: Bool { cancelTimer != nil }

	/// Whether an automatic upload may start now.
	func wait() -> Wait {
		if callCount() > 0 { return .forCalls }
		let now = clock()
		let until = [lastStartWake.map { $0 + AutoLogUploadDeferral.wakeQuiet },
					 lastPushWake.map { $0 + AutoLogUploadDeferral.wakeQuiet },
					 lastCallEnd.map { $0 + AutoLogUploadDeferral.callSettle }].compactMap { $0 }.max()
		guard let until, until > now else { return .now }
		return .seconds(until - now)
	}

	/// Keeps an upload for later and times it; `wait()` said it can't run now.
	func hold(_ reason: String) {
		merge(reason)
		reschedule()
	}

	/// Keeps an upload for later without a timer: the next wake or call end times it (the Core is off).
	func park(_ reason: String) {
		merge(reason)
		disarm()
	}

	/// A reason kept from before the app was restarted; the wake that follows times it.
	func restore(_ reason: String) {
		merge(reason)
	}

	func onWake(_ kind: Wake) {
		let now = clock()
		if kind == .push { lastPushWake = now } else { lastStartWake = now }
		if isPending { reschedule() }
	}

	/// The daily background task launched the app or started the Core itself: those starts are not a push, and
	/// the task only has about 30 s. A push, a call or a recent call end still hold the upload.
	func forgetStartWakes() {
		lastStartWake = nil
	}

	/// The last call ended.
	func onLastCallEnded() {
		lastCallEnd = clock()
		if isPending { reschedule() }
	}

	/// An upload is starting: it sends the same logs, so whatever was pending goes with it. Nil when nothing was.
	func takePending() -> String? {
		guard let reason = pendingReason else { return nil }
		disarm()
		pendingReason = nil
		onPendingChanged?(nil)
		return reason
	}

	/// "a + b" and "b + c" make "a + b + c".
	static func merged(_ current: String?, _ reason: String) -> String {
		var parts = (current ?? "").components(separatedBy: " + ").filter { !$0.isEmpty }
		for part in reason.components(separatedBy: " + ") where !part.isEmpty && !parts.contains(part) {
			parts.append(part)
		}
		return parts.joined(separator: " + ")
	}

	private func merge(_ reason: String) {
		let next = AutoLogUploadDeferral.merged(pendingReason, reason)
		guard next != pendingReason else { return }
		pendingReason = next
		onPendingChanged?(next)
	}

	private func reschedule() {
		switch wait() {
		case .forCalls:
			// Nothing to time: the last call's end does
			disarm()
		case .now:
			arm(0)
		case .seconds(let delay):
			arm(delay)
		}
	}

	private func arm(_ delay: TimeInterval) {
		disarm()
		dueAt = clock() + delay
		var cancelled = false
		let cancel = schedule(delay) { [weak self] in
			guard !cancelled else { return }
			self?.onTimer()
		}
		cancelTimer = {
			cancelled = true
			cancel()
		}
	}

	private func disarm() {
		cancelTimer?()
		cancelTimer = nil
	}

	private func onTimer() {
		cancelTimer = nil
		guard let reason = pendingReason else { return }
		let late = clock() - dueAt
		if late >= AutoLogUploadDeferral.lateTimer {
			log("Timer ran \(Int(late)) s late (app was suspended or asleep), treating it as a wake (\(reason))")
			onWake(.lateTimer)
			return
		}
		if wait() != .now {
			reschedule()
			return
		}
		onDue?()
	}
}

/// Sends the debug logs to our server on its own: after the last call ends, when the app comes back after a day,
/// and from a daily background refresh task. Large logs wait for Wi-Fi. Every one of these waits on
/// `AutoLogUploadDeferral` first, so an upload never starts during a call or just after a push, launch or Core start.
/// After a successful upload the local logs are reset, so each upload only holds what is new. Everything but the
/// network watch runs on the core queue.
final class AutoLogUploader {
	static let shared = AutoLogUploader()

	static let enabledKey = "auto_log_upload"
	static let userDisabledKey = "auto_log_upload_user_disabled"
	static let lastSuccessKey = "auto_log_upload_last_success"
	static let lastFailureKey = "auto_log_upload_last_failure"
	static let failuresKey = "auto_log_upload_failures"
	/// The reasons of an upload held back for a call or a wake, kept across a restart of the app
	static let pendingKey = "auto_log_upload_pending"
	static var refreshTaskId: String { (Bundle.main.bundleIdentifier ?? "com.acceleratenetworks.mobile") + ".autologupload" }

	private static let minInterval: TimeInterval = 30
	private static let uploadTimeout: TimeInterval = 120

	/// True while an automatic upload is running; the deferred background core stop waits for it.
	private(set) var isUploading = false
	private var waitingForWifi = false
	private var lastAttempt = Date.distantPast
	private var completions: [(Bool) -> Void] = []
	/// An automatic upload timed out; its late result must not reach the Help screen's flow
	private var timedOutPending = false
	/// The user sent logs from the Help screen; its result goes to that flow
	private var manualPending = false
	/// The daily background task started the core and waits for the upload that follows its start
	private var backgroundCompletion: ((Bool) -> Void)?
	private var backgroundTask = UIBackgroundTaskIdentifier.invalid
	private var unmetered = false
	private let pathMonitor = NWPathMonitor()
	private let deferral = AutoLogUploadDeferral(
		clock: AutoLogUploadDeferral.continuousNow,
		schedule: { delay, task in
			let item = DispatchWorkItem(block: task)
			coreQueue.asyncAfter(deadline: .now() + delay, execute: item)
			return { item.cancel() }
		},
		callCount: { AutoLogUploader.liveCore()?.calls.count ?? 0 },
		log: { Log.info("[AutoLogUploader] \($0)") }
	)

	/// The app's Core, without creating the CoreContext (it needs the shared config)
	private static func liveCore() -> Core? {
		return CoreContext.isInstantiated ? CoreContext.shared.mCore : nil
	}

	private init() {
		deferral.onDue = { [weak self] in self?.runHeld() }
		deferral.onPendingChanged = { reason in
			guard let config = AutoLogUploader.liveCore()?.config else { return }
			if let reason {
				config.setString(section: "app", key: AutoLogUploader.pendingKey, value: reason)
			} else {
				config.cleanEntry(section: "app", key: AutoLogUploader.pendingKey)
			}
		}
		pathMonitor.pathUpdateHandler = { [weak self] path in
			let unmetered = path.status == .satisfied && !path.isExpensive && !path.isConstrained
			coreQueue.async {
				guard let self else { return }
				self.unmetered = unmetered
				guard unmetered && self.waitingForWifi else { return }
				CoreContext.shared.doOnCoreQueueCoreStarted(ifOff: {}) { core in
					self.uploadIfAllowed(core: core, reason: "on Wi-Fi now")
				}
			}
		}
		pathMonitor.start(queue: DispatchQueue.global(qos: .utility))
	}

	func isEnabled(core: Core) -> Bool {
		let config = core.config
		return AutoLogUploadPolicy.isEnabled(
			provisioned: config?.getBool(section: "app", key: AutoLogUploader.enabledKey, defaultValue: false) ?? false,
			userDisabled: config?.getBool(section: "app", key: AutoLogUploader.userDisabledKey, defaultValue: false) ?? false,
			serverUrl: core.logCollectionUploadServerUrl
		)
	}

	/// Core is On (also after remote provisioning restarts it). Must run on the core queue.
	func onCoreStarted(core: Core) {
		// Logs only ever go to our own server (provisioning sets it); drop the upstream one older builds stored
		if AutoLogUploadPolicy.isUpstreamServer(core.logCollectionUploadServerUrl) {
			Log.warn("[AutoLogUploader] Removing the upstream logs sharing server URL")
			core.config?.cleanEntry(section: "misc", key: "log_collection_upload_server_url")
		}
		Core.setLogCollectionMaxFileSize(size: AutoLogUploadPolicy.maxLogFileBytes)
		if let saved = core.config?.getString(section: "app", key: AutoLogUploader.pendingKey, defaultString: ""), !saved.isEmpty {
			deferral.restore(saved)
		}
		if let completion = backgroundCompletion {
			// The daily background task started this Core: not a push, and the task only has about 30 s
			backgroundCompletion = nil
			deferral.forgetStartWakes()
			runForBackgroundTask(completion: completion)
			return
		}
		// A push may have started it, with the call's INVITE a few seconds behind: hold uploads for a while
		deferral.onWake(.coreStart)
		uploadIfDailyDue(core: core)
	}

	/// The app was launched (also in the background, by a VoIP push or the daily task). Must run on the core queue.
	func onAppLaunched() {
		deferral.onWake(.appLaunch)
	}

	/// A push reached the Core (also when it was already on). Must run on the core queue.
	func onPushReceived() {
		deferral.onWake(.push)
	}

	/// The Help screen is sending logs now. Must run on the core queue.
	func noteManualUpload() {
		manualPending = true
	}

	/// The last call was released. Must run on the core queue.
	func onLastCallReleased(core: Core) {
		deferral.onLastCallEnded()
		// Held for the settle delay after the call
		uploadIfAllowed(core: core, reason: "call ended")
	}

	func uploadIfDailyDue(core: Core, completion: ((Bool) -> Void)? = nil) {
		let last = core.config?.getString(section: "app", key: AutoLogUploader.lastSuccessKey, defaultString: "") ?? ""
		if AutoLogUploadPolicy.isDailyUploadDue(lastSuccess: TimeInterval(last) ?? 0, now: Date().timeIntervalSince1970) {
			uploadIfAllowed(core: core, reason: "daily", completion: completion)
		} else if let held = deferral.pendingReason {
			// Not due, but something waits from earlier (a call that ended before the app was suspended)
			uploadIfAllowed(core: core, reason: held, completion: completion)
		} else {
			completion?(true)
		}
	}

	/// The held upload's time came. The live Core, not one captured earlier: if it is off, the upload stays parked
	/// and the next Core start times it again.
	private func runHeld() {
		guard let reason = deferral.pendingReason else { return }
		guard let core = AutoLogUploader.liveCore(), core.globalState == .On else {
			deferral.park(reason)
			return
		}
		uploadIfAllowed(core: core, reason: reason)
	}

	/// Uploads now if allowed on this network. `completion` gets false only when an upload was tried and failed.
	func uploadIfAllowed(core: Core, reason: String, completion: ((Bool) -> Void)? = nil) {
		guard isEnabled(core: core) else {
			// Turned off: nothing held is sent either
			_ = deferral.takePending()
			completion?(true)
			return
		}
		let wait = deferral.wait()
		guard wait == .now else {
			switch wait {
			case .forCalls: Log.info("[AutoLogUploader] A call exists, holding the upload until it ends (\(reason))")
			case .seconds(let s): Log.info("[AutoLogUploader] Holding the upload for \(Int(s.rounded(.up))) s (\(reason))")
			case .now: break
			}
			deferral.hold(reason)
			// A background task need not stay alive for it: the held upload runs by itself or with the next one
			completion?(true)
			return
		}
		guard !manualPending else {
			completion?(true)
			return
		}
		let failures = core.config?.getInt(section: "app", key: AutoLogUploader.failuresKey, defaultValue: 0) ?? 0
		let lastFailure = TimeInterval(core.config?.getString(section: "app", key: AutoLogUploader.lastFailureKey, defaultString: "") ?? "") ?? 0
		if AutoLogUploadPolicy.isBackingOff(failures: failures, lastFailure: lastFailure, now: Date().timeIntervalSince1970) {
			Log.info("[AutoLogUploader] \(failures) failed upload(s), waiting before the next one (\(reason))")
			completion?(true)
			return
		}
		let bytes = logBytes(core: core)
		guard AutoLogUploadPolicy.mayUploadNow(unmetered: unmetered, logBytes: bytes) else {
			Log.info("[AutoLogUploader] \(bytes) bytes of logs on a metered network, waiting for Wi-Fi (\(reason))")
			waitingForWifi = true
			completion?(true)
			return
		}
		if let completion { completions.append(completion) }
		if isUploading { return }
		if Date().timeIntervalSince(lastAttempt) < AutoLogUploader.minInterval {
			// Calls ending back to back: the next trigger sends these
			finish(core: core, success: true)
			return
		}
		// Packing the logs holds the log lock for a moment: never while a call is being set up
		guard core.calls.isEmpty else {
			finish(core: core, success: true)
			return
		}
		// Whatever was held goes with this upload (the same logs)
		var reason = reason
		if let held = deferral.takePending() {
			reason = AutoLogUploadDeferral.merged(reason, held)
		}
		Log.info("[AutoLogUploader] Uploading \(bytes) bytes of logs (\(reason))")
		isUploading = true
		waitingForWifi = false
		lastAttempt = Date()
		DispatchQueue.main.async {
			guard self.backgroundTask == .invalid else { return }
			self.backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "AutoLogUploader") {
				self.endBackgroundTask()
			}
		}
		let started = lastAttempt
		coreQueue.asyncAfter(deadline: .now() + AutoLogUploader.uploadTimeout) {
			if self.isUploading && self.lastAttempt == started {
				Log.warn("[AutoLogUploader] No answer from the upload in time")
				self.timedOutPending = true
				self.recordFailure(core: core)
				self.finish(core: core, success: false)
			}
		}
		core.uploadLogCollection()
	}

	/// Returns true when this was an automatic upload, so the caller skips the Help screen's clipboard and toast.
	func onUploadStateChanged(core: Core, state: Core.LogCollectionUploadState, info: String) -> Bool {
		let ended = state == .Delivered || state == .NotDelivered
		if manualPending {
			// The Help screen asked: its flow shows the result, even if an automatic upload was also running
			if ended {
				manualPending = false
				timedOutPending = false
				if isUploading {
					if state == .Delivered { recordSuccess(core: core) } else { recordFailure(core: core) }
					finish(core: core, success: state == .Delivered)
				}
			}
			return false
		}
		if !isUploading {
			guard timedOutPending else { return false }
			// The result of an upload that already timed out
			if ended {
				timedOutPending = false
				if state == .Delivered {
					Log.info("[AutoLogUploader] Logs delivered after the timeout, starting new ones")
					recordSuccess(core: core)
				}
			}
			return true
		}
		switch state {
		case .Delivered:
			Log.info("[AutoLogUploader] Logs delivered, starting new ones")
			recordSuccess(core: core)
			finish(core: core, success: true)
		case .NotDelivered:
			Log.warn("[AutoLogUploader] Logs not delivered: \(info)")
			recordFailure(core: core)
			finish(core: core, success: false)
		default:
			break
		}
		return true
	}

	private func recordSuccess(core: Core) {
		core.config?.setString(section: "app", key: AutoLogUploader.lastSuccessKey, value: String(Int(Date().timeIntervalSince1970)))
		core.config?.setInt(section: "app", key: AutoLogUploader.failuresKey, value: 0)
		core.config?.cleanEntry(section: "app", key: AutoLogUploader.lastFailureKey)
		Core.resetLogCollection()
	}

	private func recordFailure(core: Core) {
		let failures = core.config?.getInt(section: "app", key: AutoLogUploader.failuresKey, defaultValue: 0) ?? 0
		core.config?.setInt(section: "app", key: AutoLogUploader.failuresKey, value: min(failures + 1, 100))
		core.config?.setString(section: "app", key: AutoLogUploader.lastFailureKey, value: String(Int(Date().timeIntervalSince1970)))
	}

	private func finish(core: Core, success: Bool) {
		isUploading = false
		let toCall = completions
		completions.removeAll()
		toCall.forEach { $0(success) }
		DispatchQueue.main.async { self.endBackgroundTask() }
	}

	private func endBackgroundTask() {
		if backgroundTask != .invalid {
			UIApplication.shared.endBackgroundTask(backgroundTask)
			backgroundTask = .invalid
		}
	}

	private func logBytes(core _: Core) -> Int64 {
		let dir = Core.getLogCollectionPath
		let prefix = Core.getLogCollectionPrefix.isEmpty ? "linphone" : Core.getLogCollectionPrefix
		return ["1", "2"].reduce(Int64(0)) { sum, n in
			let path = (dir as NSString).appendingPathComponent("\(prefix)\(n).log")
			let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)??.int64Value ?? 0
			return sum + size
		}
	}

	// MARK: daily background refresh

	/// Call before the end of application(_:didFinishLaunchingWithOptions:).
	static func registerBackgroundTask() {
		BGTaskScheduler.shared.register(forTaskWithIdentifier: refreshTaskId, using: nil) { task in
			guard let task = task as? BGAppRefreshTask else { return }
			AutoLogUploader.shared.handle(task: task)
		}
	}

	/// Asks for the next refresh in about a day; call when the app goes to the background.
	static func scheduleBackgroundRefresh() {
		let request = BGAppRefreshTaskRequest(identifier: refreshTaskId)
		request.earliestBeginDate = Date(timeIntervalSinceNow: 24 * 3600)
		do {
			try BGTaskScheduler.shared.submit(request)
		} catch {
			Log.warn("[AutoLogUploader] Could not schedule the daily upload: \(error)")
		}
	}

	/// The daily task asks a moment after it starts, so a push that came with it reaches the Core first and holds
	/// the upload. Core queue.
	private func runForBackgroundTask(completion: @escaping (Bool) -> Void) {
		coreQueue.asyncAfter(deadline: .now() + AutoLogUploadDeferral.ownStartDelay) {
			guard let core = AutoLogUploader.liveCore(), core.globalState == .On else {
				completion(true)
				return
			}
			self.uploadIfDailyDue(core: core, completion: completion)
		}
	}

	private func handle(task: BGAppRefreshTask) {
		AutoLogUploader.scheduleBackgroundRefresh()
		var done = false
		let complete: (Bool) -> Void = { success in
			DispatchQueue.main.async {
				guard !done else { return }
				done = true
				// Stop the core again if this task is what started it
				if UIApplication.shared.applicationState == .background {
					CoreContext.shared.onEnterBackground()
				}
				task.setTaskCompleted(success: success)
			}
		}
		task.expirationHandler = { complete(false) }
		// Straight on the core queue: doOnCoreQueue would wait for a start that only this task makes
		coreQueue.async {
			guard let core = CoreContext.shared.mCore, self.isEnabled(core: core) else {
				complete(true)
				return
			}
			// This task may have launched the app: that launch is not a push
			self.deferral.forgetStartWakes()
			if core.globalState == .On {
				self.runForBackgroundTask(completion: complete)
				return
			}
			// onCoreStarted runs the daily upload and hands it this completion
			self.backgroundCompletion = complete
			if core.globalState == .Off {
				Log.info("[AutoLogUploader] Starting the core for the daily upload")
				do {
					try core.start()
				} catch {
					Log.warn("[AutoLogUploader] Could not start the core for the daily upload: \(error)")
					self.backgroundCompletion = nil
					complete(false)
				}
			}
		}
	}
}
