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

import AVFAudio
import AudioToolbox
import Foundation
import linphonesw
import UIKit
import UserNotifications

/// Owns call assist for the call it was started on. The session state lives on the core queue (liblinphone calls and
/// the SIP INFO delegate run there, and so do the start and heartbeat timers, which keep working with the app in the
/// background during a call); the main thread only gets published copies for the panel.
final class CallAssistManager: ObservableObject {
	static let shared = CallAssistManager()
	static let TAG = "[CallAssist]"

	@Published private(set) var enabled = false
	@Published private(set) var state = CallAssistState()

	// Core queue only.
	private var call: Call?
	private var callDelegate: CallDelegateStub?
	private var coreState = CallAssistState()
	private var startTimer: DispatchWorkItem?
	private var watchdog: DispatchWorkItem?

	private init() {}

	// MARK: - Config

	/// Reads `[app] call_assist`; the call screen calls this when it appears.
	func refreshEnabled() {
		CoreContext.shared.doOnCoreQueue { core in
			let on = core.config?.getBool(section: CallAssistProtocol.configSection,
										  key: CallAssistProtocol.configKey, defaultValue: false) ?? false
			DispatchQueue.main.async {
				if self.enabled != on { self.enabled = on }
			}
		}
	}

	// MARK: - User actions (main thread)

	func start() {
		CoreContext.shared.doOnCoreQueue { core in
			guard let call = core.currentCall ?? core.calls.first(where: { $0.state == .StreamsRunning }) else {
				Log.warn("\(CallAssistManager.TAG) No call to assist")
				return
			}
			self.startOnQueue(core: core, call: call)
		}
	}

	private func startOnQueue(core: Core, call: Call) {
		do {
			if let current = self.call, current !== call {
				if self.coreState.isOpen {
					self.send(CallAssistProtocol.assistRequest(start: false), core: core, call: current)
				}
				self.detach(reason: "another call")
			}
			if self.call == nil {
				self.attach(call)
			}
			if self.coreState.isOpen {
				self.publish()
				return
			}
			self.coreState.requestStart()
			self.publish()
			Log.info("\(CallAssistManager.TAG) Starting on call \(call.callLog?.callId ?? "")")
			self.send(CallAssistProtocol.assistRequest(start: true), core: core, call: call)
			let timer = DispatchWorkItem { [weak self] in
				guard let self = self else { return }
				self.startTimer = nil
				if self.coreState.phase == .starting {
					Log.warn("\(CallAssistManager.TAG) No answer within \(Int(CallAssistProtocol.startTimeout)) s: unavailable on this call")
				}
				self.run(self.coreState.startTimedOut())
			}
			self.startTimer?.cancel()
			self.startTimer = timer
			coreQueue.asyncAfter(deadline: .now() + CallAssistProtocol.startTimeout, execute: timer)
		}
	}

	func stop() {
		CallAssistAlerter.shared.stop()
		CoreContext.shared.doOnCoreQueue { core in
			guard let call = self.call else { return }
			if self.coreState.isOpen {
				self.send(CallAssistProtocol.assistRequest(start: false), core: core, call: call)
			}
			self.run(self.coreState.requestStop())
		}
	}

	func setHoldForMe(_ on: Bool) {
		if on { CallAssistAlerter.shared.stop() }
		CoreContext.shared.doOnCoreQueue { core in
			self.setHoldForMeOnQueue(on, core: core)
		}
	}

	private func setHoldForMeOnQueue(_ on: Bool, core: Core) {
		guard let call = self.call, self.coreState.phase == .active else { return }
		Log.info("\(CallAssistManager.TAG) Hold For Me \(on ? "on" : "off")")
		self.send(CallAssistProtocol.holdForMeRequest(on: on), core: core, call: call)
		self.run(self.coreState.requestHoldForMe(on))
	}

	func press(_ option: CallAssistMenuOption) {
		CoreContext.shared.doOnCoreQueue { core in
			self.pressOnQueue(option, core: core)
		}
	}

	private func pressOnQueue(_ option: CallAssistMenuOption, core: Core) {
		guard let dtmf = option.dtmf else { return }
		guard let call = self.call, call.state == .StreamsRunning else {
			Log.warn("\(CallAssistManager.TAG) Cannot send DTMF: call not active")
			return
		}
		do {
			try call.sendDtmf(dtmf: dtmf)
			core.playDtmf(dtmf: dtmf, durationMs: 200)
			Log.info("\(CallAssistManager.TAG) Menu button \(option.digit) pressed")
		} catch {
			Log.error("\(CallAssistManager.TAG) Cannot send DTMF \(option.digit): \(error)")
		}
		self.coreState.pressed(digit: option.digit)
		self.publish()
	}

	// MARK: - Lab autopilot (debug and AN_LAB_TOOLS test builds only)

	/// Every call state change, from CoreContext's core delegate (core queue). Only the lab autopilot uses it: with
	/// `[app] call_assist_lab_autopilot = 1` a test build starts call assist when a call connects, presses the first
	/// menu button once, and turns Hold For Me on after 35 s, so the whole flow can run on a locked phone that nobody
	/// is holding (iPhone Mirroring is not available during calls).
	func onCallStateChanged(core: Core, call: Call, state: Call.State) {
#if DEBUG || AN_LAB_TOOLS
		guard state == .StreamsRunning, self.call == nil, AppBuildChannel.isTestBuild,
			  core.config?.getBool(section: CallAssistProtocol.configSection, key: CallAssistProtocol.configKey, defaultValue: false) == true,
			  core.config?.getBool(section: CallAssistProtocol.configSection, key: CallAssistManager.autopilotKey, defaultValue: false) == true else {
			return
		}
		Log.info("\(CallAssistManager.TAG) Lab autopilot on call \(call.callLog?.callId ?? "")")
		autopilotPressed = false
		startOnQueue(core: core, call: call)
		coreQueue.asyncAfter(deadline: .now() + 35) { [weak self] in
			guard let self = self, self.call === call, self.coreState.phase == .active, !self.coreState.holdForMe else { return }
			Log.info("\(CallAssistManager.TAG) Lab autopilot: Hold For Me on")
			self.setHoldForMeOnQueue(true, core: core)
		}
#endif
	}

	static let autopilotKey = "call_assist_lab_autopilot"
	private var autopilotPressed = true

	private func autopilotMenu(_ event: CallAssistEvent, core: Core) {
#if DEBUG || AN_LAB_TOOLS
		guard !autopilotPressed, case .menu(let options, _) = event, let first = options.first else { return }
		autopilotPressed = true
		let call = self.call
		coreQueue.asyncAfter(deadline: .now() + 4) { [weak self] in
			guard let self = self, self.call === call else { return }
			let option = self.coreState.menu.first ?? first
			Log.info("\(CallAssistManager.TAG) Lab autopilot: pressing \(option.digit) \(option.label)")
			self.pressOnQueue(option, core: core)
		}
#endif
	}

	/// The user saw the alert (tapped the panel, or the app came to the front).
	func acknowledgeAlert() {
		CallAssistAlerter.shared.stop()
		CoreContext.shared.doOnCoreQueue { _ in
			guard self.coreState.alert != nil else { return }
			self.coreState.acknowledgeAlert()
			self.publish()
		}
	}

	/// Testing aid (long press on the panel title): rings the "live person" alert after `delay` seconds, so the alert
	/// can be checked with the phone locked without a real hold queue.
	func testAlert(after delay: TimeInterval) {
		Log.info("\(CallAssistManager.TAG) Test alert in \(Int(delay)) s")
		coreQueue.asyncAfter(deadline: .now() + delay) {
			guard self.call != nil else {
				Log.warn("\(CallAssistManager.TAG) Test alert skipped: no assisted call")
				return
			}
			self.coreState.personText = "Test alert: Hi, this is Alex with billing."
			self.coreState.alert = .person
			self.publish()
			self.run([.alert(.person)])
		}
	}

	// MARK: - Core queue

	private func attach(_ call: Call) {
		let delegate = CallDelegateStub(onInfoMessageReceived: { [weak self] (call: Call, message: InfoMessage) in
			self?.onInfo(call: call, message: message)
		}, onStateChanged: { [weak self] (call: Call, cstate: Call.State, _: String) in
			guard let self = self, self.call === call else { return }
			if cstate == .End || cstate == .Released || cstate == .Error {
				self.detach(reason: "call ended")
			}
		})
		call.addDelegate(delegate: delegate)
		self.call = call
		self.callDelegate = delegate
	}

	private func detach(reason: String) {
		startTimer?.cancel()
		startTimer = nil
		watchdog?.cancel()
		watchdog = nil
		if let call = call, let delegate = callDelegate {
			call.removeDelegate(delegate: delegate)
		}
		if call != nil {
			Log.info("\(CallAssistManager.TAG) Session closed (\(reason))")
		}
		call = nil
		callDelegate = nil
		coreState = CallAssistState()
		publish()
		DispatchQueue.main.async {
			CallAssistAlerter.shared.stop()
		}
	}

	private func onInfo(call: Call, message: InfoMessage) {
		guard call === self.call, let content = message.content,
			  CallAssistProtocol.isAssistContent(type: content.type, subtype: content.subtype) else {
			return
		}
		guard let body = content.utf8Text, let event = CallAssistEvent.parse(body) else {
			Log.info("\(CallAssistManager.TAG) Ignored INFO body: \(content.utf8Text?.prefix(120) ?? "")")
			return
		}
		switch event {
		case .caption:
			break
		default:
			Log.info("\(CallAssistManager.TAG) Event \(body.prefix(200))")
		}
		run(coreState.apply(event))
		if let core = call.core {
			autopilotMenu(event, core: core)
		}
	}

	private func run(_ effects: [CallAssistState.Effect]) {
		for effect in effects {
			switch effect {
			case .alert(let kind):
				let text = coreState.personText
				Log.warn("\(CallAssistManager.TAG) Alert: \(kind)")
				DispatchQueue.main.async {
					CallAssistAlerter.shared.start(kind: kind, text: text)
				}
			case .armWatchdog:
				watchdog?.cancel()
				let item = DispatchWorkItem { [weak self] in
					guard let self = self else { return }
					self.watchdog = nil
					Log.warn("\(CallAssistManager.TAG) No Hold For Me heartbeat for \(Int(CallAssistProtocol.heartbeatTimeout)) s")
					self.run(self.coreState.heartbeatMissed())
				}
				watchdog = item
				coreQueue.asyncAfter(deadline: .now() + CallAssistProtocol.heartbeatTimeout, execute: item)
			case .disarmWatchdog:
				watchdog?.cancel()
				watchdog = nil
			case .cancelStartTimer:
				startTimer?.cancel()
				startTimer = nil
			}
		}
		publish()
	}

	private func send(_ json: String, core: Core, call: Call) {
		do {
			let info = try core.createInfoMessage()
			let content = try core.createContent()
			content.type = CallAssistProtocol.contentType
			content.subtype = CallAssistProtocol.contentSubtype
			content.utf8Text = json
			info.content = content
			try call.sendInfoMessage(info: info)
		} catch {
			Log.error("\(CallAssistManager.TAG) Cannot send INFO \(json): \(error)")
		}
	}

	private func publish() {
		let snapshot = coreState
		DispatchQueue.main.async {
			if self.state != snapshot { self.state = snapshot }
		}
	}
}

/// Rings for a Hold For Me alert. Runs on the main thread. Three layers, because the app is usually in the background
/// with the phone locked when it rings: a tone played into the call's own audio session (no category change, so the
/// call audio is not disturbed), a vibration, and a time-sensitive local notification with its own sound. Rings every
/// 3 s for up to 30 s, until the user comes back to the app or turns Hold For Me on again.
final class CallAssistAlerter {
	static let shared = CallAssistAlerter()
	static let notificationId = "an-call-assist-alert"
	private static let soundName = "an-call-assist.wav"
	private static let ringEvery: TimeInterval = 3
	private static let maxRings = 10

	private var player: AVAudioPlayer?
	private var timer: Timer?
	private var rings = 0
	private var activeObserver: Any?
	private lazy var tone: Data = CallAssistAlerter.makeTone()
	/// Route changes can take a while, so they run here and not on the main thread.
	private let routeQueue = DispatchQueue(label: "an.callassist.alert-route")
	/// Set (on routeQueue) when the alert moved the call from the earpiece to the loudspeaker.
	private var routedToSpeaker = false

	/// The phone is likely set down while Hold For Me runs, so an alert on the earpiece goes unheard.
	/// Move it to the loudspeaker only when the earpiece is the sole output: Bluetooth, headphones,
	/// car audio or a speaker the user already chose stay as they are.
	static func shouldRouteToSpeaker(outputs: [AVAudioSession.Port]) -> Bool {
		!outputs.isEmpty && outputs.allSatisfy { $0 == .builtInReceiver }
	}

	private init() {}

	var isRinging: Bool { timer != nil }

	func start(kind: CallAssistAlertKind, text: String?) {
		dispatchPrecondition(condition: .onQueue(.main))
		stopRinging()
		logContext(kind: kind)
		postNotification(kind: kind, text: text)
		do {
			try AVAudioSession.sharedInstance().setAllowHapticsAndSystemSoundsDuringRecording(true)
		} catch {
			Log.warn("\(CallAssistManager.TAG) setAllowHapticsAndSystemSoundsDuringRecording failed: \(error)")
		}
		rings = 0
		routeQueue.async { [weak self] in
			self?.routeToSpeakerIfOnEarpiece()
			DispatchQueue.main.async {
				guard let self = self, self.isRinging, self.rings == 0 else { return }
				self.ring()
			}
		}
		let timer = Timer(timeInterval: CallAssistAlerter.ringEvery, repeats: true) { [weak self] _ in
			guard let self = self else { return }
			self.rings += 1
			if self.rings >= CallAssistAlerter.maxRings {
				Log.info("\(CallAssistManager.TAG) Alert rang \(self.rings) times, stopping")
				self.stopRinging()
			} else {
				self.ring()
			}
		}
		RunLoop.main.add(timer, forMode: .common)
		self.timer = timer
		if activeObserver == nil {
			activeObserver = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification,
																	object: nil, queue: .main) { [weak self] _ in
				guard let self = self, self.isRinging else { return }
				Log.info("\(CallAssistManager.TAG) App came to the front, alert stops ringing")
				self.stopRinging()
			}
		}
	}

	/// Stops ringing and removes the notification.
	func stop() {
		DispatchQueue.main.async {
			self.stopRinging()
			UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [CallAssistAlerter.notificationId])
		}
	}

	private func stopRinging() {
		let wasRinging = timer != nil
		timer?.invalidate()
		timer = nil
		player?.stop()
		player = nil
		if wasRinging {
			try? AVAudioSession.sharedInstance().setAllowHapticsAndSystemSoundsDuringRecording(false)
		}
		routeQueue.async { [weak self] in self?.restoreRoute() }
	}

	private func routeToSpeakerIfOnEarpiece() {
		let session = AVAudioSession.sharedInstance()
		let before = session.currentRoute.outputs.map { $0.portType }
		guard CallAssistAlerter.shouldRouteToSpeaker(outputs: before) else {
			Log.info("\(CallAssistManager.TAG) Alert keeps route \(before.map { $0.rawValue }.joined(separator: ","))")
			return
		}
		do {
			try session.overrideOutputAudioPort(.speaker)
			routedToSpeaker = true
			let after = session.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ",")
			Log.info("\(CallAssistManager.TAG) Alert moved route Receiver -> \(after)")
		} catch {
			Log.warn("\(CallAssistManager.TAG) Alert cannot switch to the loudspeaker: \(error)")
		}
	}

	/// Back to the earpiece, unless the user picked another output while it rang.
	private func restoreRoute() {
		guard routedToSpeaker else { return }
		routedToSpeaker = false
		let session = AVAudioSession.sharedInstance()
		let now = session.currentRoute.outputs.map { $0.portType }
		guard now.contains(.builtInSpeaker) else {
			Log.info("\(CallAssistManager.TAG) Alert route not restored, user picked \(now.map { $0.rawValue }.joined(separator: ","))")
			return
		}
		do {
			try session.overrideOutputAudioPort(.none)
			let after = session.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ",")
			Log.info("\(CallAssistManager.TAG) Alert route restored to \(after)")
		} catch {
			Log.warn("\(CallAssistManager.TAG) Alert cannot restore the route: \(error)")
		}
	}

	private func ring() {
		AudioServicesPlayAlertSound(kSystemSoundID_Vibrate)
		do {
			let player = try AVAudioPlayer(data: tone)
			player.volume = 1.0
			let started = player.play()
			self.player = player
			if rings <= 1 {
				let route = AVAudioSession.sharedInstance().currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ",")
				Log.info("\(CallAssistManager.TAG) Alert tone started=\(started) route=\(route)")
			}
		} catch {
			Log.error("\(CallAssistManager.TAG) Alert tone failed: \(error)")
		}
	}

	private func logContext(kind: CallAssistAlertKind) {
		let app = UIApplication.shared
		let appState: String
		switch app.applicationState {
		case .active: appState = "active"
		case .inactive: appState = "inactive"
		case .background: appState = "background"
		@unknown default: appState = "unknown"
		}
		let session = AVAudioSession.sharedInstance()
		let route = session.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ",")
		Log.info("\(CallAssistManager.TAG) Alert \(kind): app=\(appState) protectedData=\(app.isProtectedDataAvailable) " +
				 "category=\(session.category.rawValue) mode=\(session.mode.rawValue) route=\(route) volume=\(session.outputVolume)")
		UNUserNotificationCenter.current().getNotificationSettings { settings in
			var line = "\(CallAssistManager.TAG) Notification settings: auth=\(settings.authorizationStatus.rawValue) " +
				"sound=\(settings.soundSetting.rawValue) lockScreen=\(settings.lockScreenSetting.rawValue)"
			if #available(iOS 15.0, *) {
				line += " timeSensitive=\(settings.timeSensitiveSetting.rawValue)"
			}
			Log.info(line)
		}
	}

	private func postNotification(kind: CallAssistAlertKind, text: String?) {
		let content = UNMutableNotificationContent()
		content.title = kind.title
		if kind == .person, let text = text, !text.isEmpty {
			content.body = "\u{201C}\(text)\u{201D}"
		} else {
			content.body = kind.body
		}
		content.sound = installNotificationSound() ? UNNotificationSound(named: UNNotificationSoundName(CallAssistAlerter.soundName)) : .default
		if #available(iOS 15.0, *) {
			content.interruptionLevel = .timeSensitive
			content.relevanceScore = 1.0
		}
		let request = UNNotificationRequest(identifier: CallAssistAlerter.notificationId, content: content, trigger: nil)
		UNUserNotificationCenter.current().add(request) { error in
			if let error = error {
				Log.error("\(CallAssistManager.TAG) Alert notification failed: \(error)")
			} else {
				Log.info("\(CallAssistManager.TAG) Alert notification posted")
			}
		}
	}

	/// Notification sounds must be files in the app's Library/Sounds (or the bundle); the tone is made in code.
	private func installNotificationSound() -> Bool {
		guard let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first else { return false }
		let dir = library.appendingPathComponent("Sounds", isDirectory: true)
		let url = dir.appendingPathComponent(CallAssistAlerter.soundName)
		if FileManager.default.fileExists(atPath: url.path) { return true }
		do {
			try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
			try tone.write(to: url, options: .atomic)
			return true
		} catch {
			Log.warn("\(CallAssistManager.TAG) Cannot install the alert sound: \(error)")
			return false
		}
	}

	/// About 1.2 s: three rising two-note chimes, 16-bit mono WAV at 16 kHz.
	static func makeTone() -> Data {
		let rate = 16000
		var samples: [Int16] = []
		let notes: [(Double, Double)] = [(880, 0.16), (1320, 0.16), (0, 0.08), (880, 0.16), (1320, 0.16), (0, 0.08),
										 (988, 0.16), (1480, 0.26)]
		for (freq, seconds) in notes {
			let n = Int(Double(rate) * seconds)
			for i in 0..<n {
				guard freq > 0 else { samples.append(0); continue }
				let t = Double(i) / Double(rate)
				let fade = min(1.0, Double(i) / 160.0, Double(n - i) / 400.0)
				let v = sin(2 * Double.pi * freq * t) * 0.9 * fade
				samples.append(Int16(max(-1, min(1, v)) * 32767))
			}
		}
		var data = Data()
		func u32(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { data.append(contentsOf: $0) } }
		func u16(_ v: UInt16) { var x = v.littleEndian; withUnsafeBytes(of: &x) { data.append(contentsOf: $0) } }
		let byteCount = UInt32(samples.count * 2)
		data.append(contentsOf: Array("RIFF".utf8)); u32(36 + byteCount)
		data.append(contentsOf: Array("WAVE".utf8))
		data.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1); u32(UInt32(rate)); u32(UInt32(rate * 2)); u16(2); u16(16)
		data.append(contentsOf: Array("data".utf8)); u32(byteCount)
		for s in samples { u16(UInt16(bitPattern: s)) }
		return data
	}
}
