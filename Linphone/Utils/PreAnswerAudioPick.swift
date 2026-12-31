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
import AVFoundation
import linphonesw

/// An audio device the user picked on the call screen
enum AudioPick: Equatable {
	case earpiece, speaker, bluetooth
}

/// The audio route picked on an outgoing call before CallKit has activated the audio session. An override set then can
/// be lost when CallKit activates the session, and the session's route says nothing yet (the icon showed the earpiece
/// and the toggle could not tell what it had done). The pick is held until the session is active and applied again
/// there. Plain values only, so it is tested on its own.
struct PendingAudioPick {
	/// An outgoing call between dialing and the answer
	private(set) var outgoingBeforeAnswer = false
	/// CallKit's audio session is active
	private(set) var sessionActive = false
	/// The pick waiting for the session
	private(set) var pending: AudioPick?

	static func isOutgoingBeforeAnswer(_ state: Call.State) -> Bool {
		switch state {
		case .OutgoingInit, .OutgoingProgress, .OutgoingRinging, .OutgoingEarlyMedia:
			return true
		default:
			return false
		}
	}

	/// The user picked a route. True when it must be held for the session (and also set on the call, so the SDK puts
	/// it on the stream it starts for early media).
	mutating func record(_ pick: AudioPick) -> Bool {
		guard outgoingBeforeAnswer, !sessionActive else {
			pending = nil
			return false
		}
		pending = pick
		return true
	}

	/// What the speaker button acts on: the held pick before the session is active, else the session's route
	func speakerIsOn(routeHasSpeaker: Bool) -> Bool {
		if let pick = iconPick { return pick == .speaker }
		return routeHasSpeaker
	}

	/// The pick the icon shows while the session's route says nothing yet
	var iconPick: AudioPick? {
		return sessionActive ? nil : pending
	}

	/// CallKit activated the session: the held pick to apply now, once
	mutating func sessionActivated() -> AudioPick? {
		sessionActive = true
		let pick = pending
		pending = nil
		return pick
	}

	mutating func sessionDeactivated() {
		sessionActive = false
	}

	/// From the call state changes. A pick still held at the answer stays until the session is active.
	mutating func callStateChanged(outgoingBeforeAnswer: Bool) {
		self.outgoingBeforeAnswer = outgoingBeforeAnswer
	}

	/// No call left, or CallKit reset: nothing to apply any more
	mutating func reset() {
		outgoingBeforeAnswer = false
		pending = nil
	}
}

/// The app's one PendingAudioPick, used from the main thread (call screen) and the core queue (call states, CallKit)
final class PreAnswerAudioRoute {
	static let shared = PreAnswerAudioRoute()

	private static let TAG = "[PreAnswerAudioRoute]"

	/// Posted on the main thread when a pick is held, for the speaker icon: no route change comes before the session
	/// is active
	static let changedNotification = Notification.Name("PreAnswerAudioPickChanged")

	private let lock = NSLock()
	private var state = PendingAudioPick()

	private func withState<T>(_ body: (inout PendingAudioPick) -> T) -> T {
		lock.lock()
		defer { lock.unlock() }
		return body(&state)
	}

	/// The call screen: the user picked a route and the session override was set. Before CallKit's session is active,
	/// the pick is also set on the call and held for didActivate.
	func userPicked(_ pick: AudioPick) {
		let held = withState { $0.record(pick) }
		guard held else { return }
		NotificationCenter.default.post(name: PreAnswerAudioRoute.changedNotification, object: nil)
		Log.info("\(PreAnswerAudioRoute.TAG) \(pick) picked before the audio session is active, holding it")
		CoreContext.shared.doOnCoreQueue { core in
			PreAnswerAudioRoute.setOnCall(pick, core: core)
		}
	}

	/// The pick as the call's output device: the SDK applies it to the stream it starts for early media. Core queue.
	private static func setOnCall(_ pick: AudioPick, core: Core) {
		guard let call = core.currentCall ?? core.calls.first else { return }
		switch pick {
		case .speaker:
			AudioRouteUtils.routeAudioToSpeaker(core: core, call: call)
		case .earpiece:
			if AudioRouteUtils.isHeadsetAudioRouteAvailable(core: core) {
				AudioRouteUtils.routeAudioToHeadset(core: core, call: call)
			} else {
				AudioRouteUtils.routeAudioToEarpiece(core: core, call: call)
			}
		case .bluetooth:
			AudioRouteUtils.routeAudioToBluetooth(core: core, call: call)
		}
	}

	var iconPick: AudioPick? {
		return withState { $0.iconPick }
	}

	func speakerIsOn(routeHasSpeaker: Bool) -> Bool {
		return withState { $0.speakerIsOn(routeHasSpeaker: routeHasSpeaker) }
	}

	/// Core queue, from TelecomManager. Any outgoing call not answered yet counts, so a state change of another call
	/// (a held one) does not drop the pick.
	func callStateChanged(core: Core, state: Call.State) {
		if (state == .End || state == .Error || state == .Released) && core.callsNb <= 1 {
			withState { $0.reset() }
			return
		}
		let beforeAnswer = core.calls.contains { PendingAudioPick.isOutgoingBeforeAnswer($0.state) }
		withState { $0.callStateChanged(outgoingBeforeAnswer: beforeAnswer) }
	}

	/// Core queue, from ProviderDelegate.didActivate, after the core activated its audio session
	func sessionActivated(core: Core) {
		guard let pick = withState({ $0.sessionActivated() }) else { return }
		Log.info("\(PreAnswerAudioRoute.TAG) Audio session active, applying the \(pick) picked before")
		let session = AVAudioSession.sharedInstance()
		do {
			switch pick {
			case .speaker:
				try session.overrideOutputAudioPort(.speaker)
			case .earpiece:
				try session.overrideOutputAudioPort(.none)
			case .bluetooth:
				try session.overrideOutputAudioPort(.none)
				if let input = session.availableInputs?.first(where: { $0.portType.rawValue.contains("Bluetooth") }) {
					try session.setPreferredInput(input)
				}
			}
		} catch {
			Log.error("\(PreAnswerAudioRoute.TAG) Failed to apply the \(pick) picked before: \(error)")
		}
		PreAnswerAudioRoute.setOnCall(pick, core: core)
	}

	func sessionDeactivated() {
		withState { $0.sessionDeactivated() }
	}

	func reset() {
		withState { $0.reset() }
	}
}
