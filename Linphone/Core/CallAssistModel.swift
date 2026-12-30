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

import Foundation

/// Call assist: the PBX listens to the far end of a call and sends live captions, menu options and Hold For Me state
/// back to the app as SIP INFO (application/vnd.an-assist+json) inside the call. This file holds the wire format and
/// the panel's state; it has no liblinphone or UIKit code so it can be unit tested on its own.
enum CallAssistProtocol {
	static let contentType = "application"
	static let contentSubtype = "vnd.an-assist+json"
	/// `[app] call_assist` turns the in-call entry on (provisioning sets it; default off).
	static let configSection = "app"
	static let configKey = "call_assist"
	/// No `started` within this many seconds: the PBX does not offer call assist on this call.
	static let startTimeout: TimeInterval = 6
	/// While Hold For Me is on the PBX sends a heartbeat every 10 s; none for this long means it lost us.
	static let heartbeatTimeout: TimeInterval = 25

	static func isAssistContent(type: String?, subtype: String?) -> Bool {
		return type?.lowercased() == contentType && subtype?.lowercased() == contentSubtype
	}

	static func assistRequest(start: Bool) -> String {
		return "{\"type\":\"assist\",\"action\":\"\(start ? "start" : "stop")\"}"
	}

	static func holdForMeRequest(on: Bool) -> String {
		return "{\"type\":\"holdforme\",\"action\":\"\(on ? "on" : "off")\"}"
	}
}

struct CallAssistMenuOption: Equatable, Identifiable {
	let digit: String
	let label: String
	var id: String { digit }

	/// The DTMF character for this button, or nil when the digit is not a single keypad key.
	var dtmf: CChar? {
		guard digit.count == 1, let c = digit.first, "0123456789*#ABCD".contains(c) else { return nil }
		return CChar(c.asciiValue!)
	}
}

enum CallAssistHoldState: Equatable {
	case onHold, ivr, music, assistant, person, off, failed
	case other(String)

	init(raw: String) {
		switch raw {
		case "on_hold": self = .onHold
		case "ivr": self = .ivr
		case "music": self = .music
		case "assistant": self = .assistant
		case "person": self = .person
		case "off": self = .off
		case "failed": self = .failed
		default: self = .other(raw)
		}
	}

	/// What the panel shows next to the Hold For Me switch.
	var label: String {
		switch self {
		case .onHold: return "On hold"
		case .ivr: return "Recording playing"
		case .music: return "Hold music"
		case .assistant: return "Virtual assistant"
		case .person: return "Live person!"
		case .off: return "Off"
		case .failed: return "Hold For Me stopped working"
		case .other: return "Listening"
		}
	}
}

enum CallAssistEvent: Equatable {
	case started
	case caption(text: String, partial: Bool)
	case menu(options: [CallAssistMenuOption], pressed: String?)
	/// Options the PBX remembers from earlier calls to this business, before they are heard on this call.
	case menuAhead(options: [CallAssistMenuOption], waitP50: Double?, waitP90: Double?)
	case hold(state: CallAssistHoldState, reason: String?, heartbeat: Bool, text: String?)
	case stopped(reason: String?)

	/// Parses one INFO body. Unknown types and malformed bodies give nil (newer servers may add types).
	static func parse(_ body: String) -> CallAssistEvent? {
		guard let data = body.data(using: .utf8),
			  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
			  let type = obj["type"] as? String else {
			return nil
		}
		switch type {
		case "started":
			return .started
		case "caption":
			guard let text = obj["text"] as? String else { return nil }
			return .caption(text: text, partial: (obj["partial"] as? Bool) ?? false)
		case "menu":
			let options = parseOptions(obj["options"])
			var pressed: String?
			if let p = obj["pressed"] as? String {
				pressed = p
			} else if let p = obj["pressed"] as? Int {
				pressed = String(p)
			}
			return .menu(options: options, pressed: pressed)
		case "menu_ahead":
			let wait = obj["wait"] as? [String: Any]
			return .menuAhead(options: parseOptions(obj["options"]),
							  waitP50: (wait?["p50_s"] as? NSNumber)?.doubleValue,
							  waitP90: (wait?["p90_s"] as? NSNumber)?.doubleValue)
		case "hold":
			guard let state = obj["state"] as? String else { return nil }
			return .hold(state: CallAssistHoldState(raw: state),
						 reason: obj["reason"] as? String,
						 heartbeat: (obj["heartbeat"] as? Bool) ?? false,
						 text: obj["text"] as? String)
		case "stopped":
			return .stopped(reason: obj["reason"] as? String)
		default:
			return nil
		}
	}

	private static func parseOptions(_ value: Any?) -> [CallAssistMenuOption] {
		let raw = value as? [[String: Any]] ?? []
		return raw.compactMap { o in
			let digit: String
			if let d = o["digit"] as? String {
				digit = d
			} else if let d = o["digit"] as? Int {
				digit = String(d)
			} else {
				return nil
			}
			return CallAssistMenuOption(digit: digit, label: (o["label"] as? String) ?? "")
		}
	}
}

enum CallAssistAlertKind: Equatable {
	/// A live person picked up.
	case person
	/// The PBX reported Hold For Me failed, or stopped call assist while Hold For Me was on.
	case failed
	/// No word from the PBX for `heartbeatTimeout` while Hold For Me was on.
	case lostContact

	var title: String {
		switch self {
		case .person: return "Live person!"
		case .failed, .lostContact: return "Hold For Me stopped"
		}
	}

	var body: String {
		switch self {
		case .person: return "Someone picked up. Go back to your call."
		case .failed: return "Hold For Me stopped working. Check your call."
		case .lostContact: return "Hold For Me lost contact with the phone system. Check your call."
		}
	}
}

struct CallAssistCaptionLine: Equatable, Identifiable {
	let id: Int
	var text: String
	var open: Bool
}

/// The panel's state for one call. Every change goes through these methods; they return what the session has to do
/// (ring, arm or disarm the heartbeat watchdog).
struct CallAssistState: Equatable {
	enum Phase: Equatable {
		case idle, starting, active, unavailable
	}

	enum Effect: Equatable {
		case alert(CallAssistAlertKind)
		case armWatchdog
		case disarmWatchdog
		case cancelStartTimer
	}

	static let maxLines = 3

	var phase: Phase = .idle
	var lines: [CallAssistCaptionLine] = []
	var menu: [CallAssistMenuOption] = []
	/// Remembered options shown dimmed until a heard menu confirms them.
	var menuAhead: [CallAssistMenuOption] = []
	/// "Usual wait" from earlier calls to this business, e.g. "4-8 min".
	var usualWait: String?
	/// The button the user pressed; the buttons stay greyed until the next menu arrives.
	var pressedDigit: String?
	var holdForMe = false
	var holdState: CallAssistHoldState?
	/// What the PBX heard when it decided a person picked up.
	var personText: String?
	var holdNote: String?
	var alert: CallAssistAlertKind?
	private var nextLineId = 0

	var isOpen: Bool { phase == .starting || phase == .active }

	mutating func requestStart() {
		self = CallAssistState()
		phase = .starting
	}

	/// The start timer fired: still no `started`.
	mutating func startTimedOut() -> [Effect] {
		guard phase == .starting else { return [] }
		phase = .unavailable
		return []
	}

	/// The user closed the panel (the session sends `assist stop`).
	mutating func requestStop() -> [Effect] {
		self = CallAssistState()
		return [.disarmWatchdog, .cancelStartTimer]
	}

	mutating func requestHoldForMe(_ on: Bool) -> [Effect] {
		holdForMe = on
		personText = nil
		holdNote = nil
		if on {
			holdState = .onHold
			alert = nil
			return [.armWatchdog]
		}
		holdState = nil
		return [.disarmWatchdog]
	}

	mutating func pressed(digit: String) {
		pressedDigit = digit
	}

	/// The heartbeat watchdog fired.
	mutating func heartbeatMissed() -> [Effect] {
		guard holdForMe else { return [] }
		holdForMe = false
		holdState = .failed
		holdNote = "No word from the phone system"
		alert = .lostContact
		return [.alert(.lostContact)]
	}

	mutating func acknowledgeAlert() {
		alert = nil
	}

	mutating func apply(_ event: CallAssistEvent) -> [Effect] {
		// After the user closed the panel, late events from the PBX are dropped. A PBX that answers after the start
		// timer gave up is working after all, so the panel opens again.
		switch event {
		case .started, .stopped:
			break
		default:
			if phase == .idle { return [] }
			if phase != .active { phase = .active }
		}
		switch event {
		case .started:
			if phase == .idle { return [] }
			phase = .active
			return [.cancelStartTimer]

		case .caption(let text, let partial):
			let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
			if let last = lines.indices.last, lines[last].open {
				if trimmed.isEmpty && partial {
					return []
				}
				lines[last].text = trimmed
				lines[last].open = partial
			} else {
				guard !trimmed.isEmpty else { return [] }
				lines.append(CallAssistCaptionLine(id: nextLineId, text: trimmed, open: partial))
				nextLineId += 1
			}
			if lines.count > CallAssistState.maxLines {
				lines.removeFirst(lines.count - CallAssistState.maxLines)
			}
			return []

		case .menu(let options, _):
			menu = options
			pressedDigit = nil
			if !options.isEmpty {
				menuAhead = []
			}
			return []

		case .menuAhead(let options, let p50, let p90):
			menuAhead = options
			usualWait = CallAssistState.waitText(p50: p50, p90: p90)
			return []

		case .hold(let state, let reason, _, let text):
			var effects: [Effect] = []
			switch state {
			case .person:
				let wasOn = holdForMe
				holdForMe = false
				holdState = .person
				personText = text
				holdNote = nil
				effects.append(.disarmWatchdog)
				if wasOn || alert != .person {
					alert = .person
					effects.append(.alert(.person))
				}
			case .off:
				holdForMe = false
				// Keep "Live person!" on screen after the PBX turns Hold For Me off behind it.
				if holdState != .person {
					holdState = nil
				}
				holdNote = reason == "you_spoke" ? "Turned off: you spoke" : nil
				effects.append(.disarmWatchdog)
			case .failed:
				let wasFailed = holdState == .failed
				holdState = .failed
				holdNote = CallAssistState.failureNote(reason)
				if holdForMe {
					effects.append(.armWatchdog)
				}
				if !wasFailed {
					alert = .failed
					effects.append(.alert(.failed))
				}
			default:
				holdForMe = true
				holdState = state
				holdNote = nil
				effects.append(.armWatchdog)
			}
			return effects

		case .stopped(let reason):
			if phase == .idle { return [] }
			let holdWasOn = holdForMe
			let wasStarting = phase == .starting
			let keepAlert = alert
			self = CallAssistState()
			phase = (reason == "unavailable" || wasStarting) ? .unavailable : .idle
			var effects: [Effect] = [.disarmWatchdog, .cancelStartTimer]
			if holdWasOn {
				alert = .failed
				effects.append(.alert(.failed))
			} else {
				alert = keepAlert
			}
			return effects
		}
	}

	static func waitText(p50: Double?, p90: Double?) -> String? {
		func minutes(_ s: Double) -> Int { max(1, Int((s / 60).rounded())) }
		switch (p50, p90) {
		case let (a?, b?) where minutes(b) > minutes(a):
			return "Usual wait \(minutes(a))-\(minutes(b)) min"
		case let (a?, _):
			return "Usual wait about \(minutes(a)) min"
		default:
			return nil
		}
	}

	static func failureNote(_ reason: String?) -> String? {
		switch reason {
		case "no_audio": return "No audio from the call"
		case "no_speech_service": return "Speech service unavailable"
		default: return nil
		}
	}
}
