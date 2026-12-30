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
import XCTest
@testable import LinphoneApp

final class CallAssistEventParsingTests: XCTestCase {

	func testStarted() {
		XCTAssertEqual(CallAssistEvent.parse("{\"type\":\"started\"}"), .started)
	}

	func testPartialAndFinalCaptions() {
		XCTAssertEqual(CallAssistEvent.parse("{\"type\":\"caption\",\"text\":\"for billing\",\"start\":1.2,\"partial\":true}"),
					   .caption(text: "for billing", partial: true))
		XCTAssertEqual(CallAssistEvent.parse("{\"type\":\"caption\",\"text\":\"for billing press 2\",\"start\":1.2,\"end\":3.4}"),
					   .caption(text: "for billing press 2", partial: false))
	}

	func testCaptionWithUnicodeEscapesFromFreeSwitch() {
		// an-callassist sends quotes and apostrophes as \u escapes so FreeSWITCH's argument parser leaves them alone.
		let body = "{\"type\":\"caption\",\"text\":\"we\\u0027re \\u0022open\\u0022\",\"start\":0.5,\"end\":1.5}"
		XCTAssertEqual(CallAssistEvent.parse(body), .caption(text: "we're \"open\"", partial: false))
	}

	func testMenu() {
		let body = "{\"type\":\"menu\",\"options\":[{\"digit\":\"2\",\"label\":\"Billing\"},{\"digit\":\"*\",\"label\":\"Repeat\"}]}"
		XCTAssertEqual(CallAssistEvent.parse(body), .menu(options: [
			CallAssistMenuOption(digit: "2", label: "Billing"),
			CallAssistMenuOption(digit: "*", label: "Repeat")
		], pressed: nil))
	}

	func testMenuClearedAfterPress() {
		XCTAssertEqual(CallAssistEvent.parse("{\"type\":\"menu\",\"options\":[],\"pressed\":\"2\"}"),
					   .menu(options: [], pressed: "2"))
	}

	func testMenuNumericDigit() {
		XCTAssertEqual(CallAssistEvent.parse("{\"type\":\"menu\",\"options\":[{\"digit\":3,\"label\":\"Sales\"}]}"),
					   .menu(options: [CallAssistMenuOption(digit: "3", label: "Sales")], pressed: nil))
	}

	func testHoldStates() {
		XCTAssertEqual(CallAssistEvent.parse("{\"type\":\"hold\",\"state\":\"music\"}"),
					   .hold(state: .music, reason: nil, heartbeat: false, text: nil))
		XCTAssertEqual(CallAssistEvent.parse("{\"type\":\"hold\",\"state\":\"ivr\",\"heartbeat\":true}"),
					   .hold(state: .ivr, reason: nil, heartbeat: true, text: nil))
		XCTAssertEqual(CallAssistEvent.parse("{\"type\":\"hold\",\"state\":\"person\",\"text\":\"Hi, this is Alex\"}"),
					   .hold(state: .person, reason: nil, heartbeat: false, text: "Hi, this is Alex"))
		XCTAssertEqual(CallAssistEvent.parse("{\"type\":\"hold\",\"state\":\"failed\",\"reason\":\"no_audio\"}"),
					   .hold(state: .failed, reason: "no_audio", heartbeat: false, text: nil))
		XCTAssertEqual(CallAssistEvent.parse("{\"type\":\"hold\",\"state\":\"something_new\"}"),
					   .hold(state: .other("something_new"), reason: nil, heartbeat: false, text: nil))
	}

	func testMenuAhead() {
		let body = "{\"type\":\"menu_ahead\",\"options\":[{\"digit\":\"2\",\"label\":\"Billing\"}],\"wait\":{\"p50_s\":240,\"p90_s\":480,\"n\":5}}"
		XCTAssertEqual(CallAssistEvent.parse(body), .menuAhead(options: [CallAssistMenuOption(digit: "2", label: "Billing")], waitP50: 240, waitP90: 480))
		XCTAssertEqual(CallAssistEvent.parse("{\"type\":\"menu_ahead\",\"options\":[]}"), .menuAhead(options: [], waitP50: nil, waitP90: nil))
	}

	func testStopped() {
		XCTAssertEqual(CallAssistEvent.parse("{\"type\":\"stopped\",\"reason\":\"unavailable\"}"), .stopped(reason: "unavailable"))
	}

	func testUnknownAndMalformed() {
		XCTAssertNil(CallAssistEvent.parse("{\"type\":\"future_thing\"}"))
		XCTAssertNil(CallAssistEvent.parse("not json"))
		XCTAssertNil(CallAssistEvent.parse("[1,2]"))
		XCTAssertNil(CallAssistEvent.parse("{\"type\":\"caption\"}"))
		XCTAssertNil(CallAssistEvent.parse("{\"type\":\"hold\"}"))
	}

	func testRequests() throws {
		for (json, type, action) in [(CallAssistProtocol.assistRequest(start: true), "assist", "start"),
									 (CallAssistProtocol.assistRequest(start: false), "assist", "stop"),
									 (CallAssistProtocol.holdForMeRequest(on: true), "holdforme", "on"),
									 (CallAssistProtocol.holdForMeRequest(on: false), "holdforme", "off")] {
			let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: String])
			XCTAssertEqual(obj, ["type": type, "action": action])
		}
	}

	func testContentTypeMatch() {
		XCTAssertTrue(CallAssistProtocol.isAssistContent(type: "application", subtype: "vnd.an-assist+json"))
		XCTAssertTrue(CallAssistProtocol.isAssistContent(type: "Application", subtype: "VND.AN-ASSIST+JSON"))
		XCTAssertFalse(CallAssistProtocol.isAssistContent(type: "application", subtype: "dtmf-relay"))
		XCTAssertFalse(CallAssistProtocol.isAssistContent(type: nil, subtype: nil))
	}

	func testDtmfCharacters() {
		XCTAssertEqual(CallAssistMenuOption(digit: "2", label: "").dtmf, CChar(UInt8(ascii: "2")))
		XCTAssertEqual(CallAssistMenuOption(digit: "#", label: "").dtmf, CChar(UInt8(ascii: "#")))
		XCTAssertEqual(CallAssistMenuOption(digit: "*", label: "").dtmf, CChar(UInt8(ascii: "*")))
		XCTAssertNil(CallAssistMenuOption(digit: "12", label: "").dtmf)
		XCTAssertNil(CallAssistMenuOption(digit: "x", label: "").dtmf)
	}

	func testHoldLabels() {
		XCTAssertEqual(CallAssistHoldState.onHold.label, "On hold")
		XCTAssertEqual(CallAssistHoldState.ivr.label, "Recording playing")
		XCTAssertEqual(CallAssistHoldState.music.label, "Hold music")
		XCTAssertEqual(CallAssistHoldState.assistant.label, "Virtual assistant")
		XCTAssertEqual(CallAssistHoldState.person.label, "Live person!")
	}
}

final class CallAssistStateTests: XCTestCase {

	private func active() -> CallAssistState {
		var s = CallAssistState()
		s.requestStart()
		XCTAssertEqual(s.phase, .starting)
		XCTAssertEqual(s.apply(.started), [.cancelStartTimer])
		XCTAssertEqual(s.phase, .active)
		return s
	}

	func testStartTimeoutMakesUnavailable() {
		var s = CallAssistState()
		s.requestStart()
		_ = s.startTimedOut()
		XCTAssertEqual(s.phase, .unavailable)
	}

	func testStartTimeoutAfterStartedDoesNothing() {
		var s = active()
		_ = s.startTimedOut()
		XCTAssertEqual(s.phase, .active)
	}

	func testLateStartedAfterTimeoutOpensPanel() {
		var s = CallAssistState()
		s.requestStart()
		_ = s.startTimedOut()
		_ = s.apply(.started)
		XCTAssertEqual(s.phase, .active)
	}

	func testStoppedUnavailableWhileStarting() {
		var s = CallAssistState()
		s.requestStart()
		_ = s.apply(.stopped(reason: "unavailable"))
		XCTAssertEqual(s.phase, .unavailable)
	}

	func testPartialReplacesOpenLineThenFinalCloses() {
		var s = active()
		_ = s.apply(.caption(text: "thank you", partial: true))
		_ = s.apply(.caption(text: "thank you for calling", partial: true))
		XCTAssertEqual(s.lines.map(\.text), ["thank you for calling"])
		XCTAssertTrue(s.lines[0].open)
		_ = s.apply(.caption(text: "Thank you for calling Acme.", partial: false))
		XCTAssertEqual(s.lines.map(\.text), ["Thank you for calling Acme."])
		XCTAssertFalse(s.lines[0].open)
		_ = s.apply(.caption(text: "for billing", partial: true))
		XCTAssertEqual(s.lines.map(\.text), ["Thank you for calling Acme.", "for billing"])
	}

	func testFinalWithoutPartialAppends() {
		var s = active()
		_ = s.apply(.caption(text: "one", partial: false))
		_ = s.apply(.caption(text: "two", partial: false))
		XCTAssertEqual(s.lines.map(\.text), ["one", "two"])
	}

	func testCaptionsKeepLastThreeLines() {
		var s = active()
		for i in 1...5 {
			_ = s.apply(.caption(text: "line \(i)", partial: false))
		}
		XCTAssertEqual(s.lines.map(\.text), ["line 3", "line 4", "line 5"])
		XCTAssertEqual(Set(s.lines.map(\.id)).count, 3)
	}

	func testEmptyCaptionsIgnored() {
		var s = active()
		_ = s.apply(.caption(text: "  ", partial: true))
		_ = s.apply(.caption(text: "", partial: false))
		XCTAssertTrue(s.lines.isEmpty)
	}

	func testMenuReplacesButtonsAndPressGreysUntilNextMenu() {
		var s = active()
		_ = s.apply(.menu(options: [CallAssistMenuOption(digit: "1", label: "Sales"),
									CallAssistMenuOption(digit: "2", label: "Billing")], pressed: nil))
		XCTAssertEqual(s.menu.count, 2)
		s.pressed(digit: "2")
		XCTAssertEqual(s.pressedDigit, "2")
		_ = s.apply(.menu(options: [], pressed: "2"))
		XCTAssertTrue(s.menu.isEmpty)
		XCTAssertNil(s.pressedDigit)
		_ = s.apply(.menu(options: [CallAssistMenuOption(digit: "3", label: "Payments")], pressed: nil))
		XCTAssertEqual(s.menu.map(\.digit), ["3"])
	}

	func testHoldForMeFlowToPerson() {
		var s = active()
		XCTAssertEqual(s.requestHoldForMe(true), [.armWatchdog])
		XCTAssertEqual(s.holdState, .onHold)
		XCTAssertEqual(s.apply(.hold(state: .onHold, reason: nil, heartbeat: false, text: nil)), [.armWatchdog])
		XCTAssertEqual(s.apply(.hold(state: .music, reason: nil, heartbeat: true, text: nil)), [.armWatchdog])
		XCTAssertEqual(s.holdState, .music)
		XCTAssertEqual(s.apply(.hold(state: .ivr, reason: nil, heartbeat: false, text: nil)), [.armWatchdog])
		XCTAssertEqual(s.holdState?.label, "Recording playing")
		let effects = s.apply(.hold(state: .person, reason: nil, heartbeat: false, text: "Hi, this is Alex"))
		XCTAssertEqual(effects, [.disarmWatchdog, .alert(.person)])
		XCTAssertFalse(s.holdForMe)
		XCTAssertEqual(s.alert, .person)
		XCTAssertEqual(s.personText, "Hi, this is Alex")
		// The PBX turns Hold For Me off behind the person: no second alert, the person stays on screen.
		XCTAssertEqual(s.apply(.hold(state: .off, reason: nil, heartbeat: false, text: nil)), [.disarmWatchdog])
		XCTAssertEqual(s.holdState, .person)
		XCTAssertEqual(s.alert, .person)
	}

	func testSecondPersonEventDoesNotRingAgain() {
		var s = active()
		_ = s.requestHoldForMe(true)
		_ = s.apply(.hold(state: .person, reason: nil, heartbeat: false, text: "Hello?"))
		XCTAssertEqual(s.apply(.hold(state: .person, reason: nil, heartbeat: false, text: "Hello?")), [.disarmWatchdog])
	}

	func testServerTurnsHoldOffWhenUserSpoke() {
		var s = active()
		_ = s.requestHoldForMe(true)
		XCTAssertEqual(s.apply(.hold(state: .off, reason: "you_spoke", heartbeat: false, text: nil)), [.disarmWatchdog])
		XCTAssertFalse(s.holdForMe)
		XCTAssertNil(s.holdState)
		XCTAssertEqual(s.holdNote, "Turned off: you spoke")
		XCTAssertNil(s.alert)
	}

	func testFailedAlertsOnceThenHeartbeatsKeepWatchdog() {
		var s = active()
		_ = s.requestHoldForMe(true)
		XCTAssertEqual(s.apply(.hold(state: .failed, reason: "no_audio", heartbeat: false, text: nil)),
					   [.armWatchdog, .alert(.failed)])
		XCTAssertEqual(s.holdNote, "No audio from the call")
		XCTAssertEqual(s.apply(.hold(state: .failed, reason: "no_audio", heartbeat: true, text: nil)), [.armWatchdog])
	}

	func testMissedHeartbeatAlertsOnlyWhileOn() {
		var s = active()
		XCTAssertEqual(s.heartbeatMissed(), [])
		_ = s.requestHoldForMe(true)
		XCTAssertEqual(s.heartbeatMissed(), [.alert(.lostContact)])
		XCTAssertEqual(s.holdState, .failed)
		XCTAssertFalse(s.holdForMe)
		XCTAssertEqual(s.heartbeatMissed(), [])
	}

	func testUserTurnsHoldOff() {
		var s = active()
		_ = s.requestHoldForMe(true)
		XCTAssertEqual(s.requestHoldForMe(false), [.disarmWatchdog])
		XCTAssertNil(s.holdState)
		XCTAssertEqual(s.heartbeatMissed(), [])
	}

	func testStoppedWhileHoldForMeOnAlerts() {
		var s = active()
		_ = s.requestHoldForMe(true)
		let effects = s.apply(.stopped(reason: "stopped"))
		XCTAssertEqual(effects, [.disarmWatchdog, .cancelStartTimer, .alert(.failed)])
		XCTAssertEqual(s.phase, .idle)
		XCTAssertEqual(s.alert, .failed)
	}

	func testStoppedClearsPanel() {
		var s = active()
		_ = s.apply(.caption(text: "hello", partial: false))
		_ = s.apply(.menu(options: [CallAssistMenuOption(digit: "1", label: "Sales")], pressed: nil))
		XCTAssertEqual(s.apply(.stopped(reason: "stopped")), [.disarmWatchdog, .cancelStartTimer])
		XCTAssertEqual(s.phase, .idle)
		XCTAssertTrue(s.lines.isEmpty)
		XCTAssertTrue(s.menu.isEmpty)
		XCTAssertNil(s.alert)
	}

	func testUserStopDropsLateEvents() {
		var s = active()
		_ = s.requestHoldForMe(true)
		XCTAssertEqual(s.requestStop(), [.disarmWatchdog, .cancelStartTimer])
		XCTAssertEqual(s.phase, .idle)
		XCTAssertEqual(s.apply(.caption(text: "late", partial: false)), [])
		XCTAssertEqual(s.apply(.hold(state: .person, reason: nil, heartbeat: false, text: "late")), [])
		XCTAssertEqual(s.apply(.stopped(reason: "stopped")), [])
		XCTAssertEqual(s.apply(.started), [])
		XCTAssertEqual(s, CallAssistState())
	}

	func testHoldEventTurnsToggleOnToFollowServer() {
		var s = active()
		_ = s.apply(.hold(state: .music, reason: nil, heartbeat: false, text: nil))
		XCTAssertTrue(s.holdForMe)
	}

	func testAcknowledgeClearsAlert() {
		var s = active()
		_ = s.requestHoldForMe(true)
		_ = s.apply(.hold(state: .person, reason: nil, heartbeat: false, text: nil))
		s.acknowledgeAlert()
		XCTAssertNil(s.alert)
	}

	func testMenuAheadShownUntilHeardMenuConfirms() {
		var s = active()
		let ahead = [CallAssistMenuOption(digit: "2", label: "Billing"), CallAssistMenuOption(digit: "3", label: "Outages")]
		_ = s.apply(.menuAhead(options: ahead, waitP50: 240, waitP90: 480))
		XCTAssertEqual(s.menuAhead, ahead)
		XCTAssertTrue(s.menu.isEmpty)
		XCTAssertEqual(s.usualWait, "Usual wait 4-8 min")
		_ = s.apply(.menu(options: [], pressed: "1"))
		XCTAssertEqual(s.menuAhead, ahead)
		_ = s.apply(.menu(options: [CallAssistMenuOption(digit: "2", label: "Billing")], pressed: nil))
		XCTAssertTrue(s.menuAhead.isEmpty)
		XCTAssertEqual(s.menu.map(\.digit), ["2"])
	}

	func testWaitText() {
		XCTAssertEqual(CallAssistState.waitText(p50: 240, p90: 480), "Usual wait 4-8 min")
		XCTAssertEqual(CallAssistState.waitText(p50: 90, p90: nil), "Usual wait about 2 min")
		XCTAssertEqual(CallAssistState.waitText(p50: 60, p90: 70), "Usual wait about 1 min")
		XCTAssertNil(CallAssistState.waitText(p50: nil, p90: nil))
	}

	func testToneIsAValidWav() {
		let data = CallAssistAlerter.makeTone()
		XCTAssertEqual(String(decoding: data.prefix(4), as: UTF8.self), "RIFF")
		XCTAssertEqual(String(decoding: data[8..<12], as: UTF8.self), "WAVE")
		XCTAssertGreaterThan(data.count, 16000 * 2)
		XCTAssertLessThan(data.count, 16000 * 2 * 3)
	}

	func testAlertUsesLoudspeakerOnlyFromEarpiece() {
		XCTAssertTrue(CallAssistAlerter.shouldRouteToSpeaker(outputs: [.builtInReceiver]))
		XCTAssertFalse(CallAssistAlerter.shouldRouteToSpeaker(outputs: [.builtInSpeaker]))
		XCTAssertFalse(CallAssistAlerter.shouldRouteToSpeaker(outputs: [.bluetoothHFP]))
		XCTAssertFalse(CallAssistAlerter.shouldRouteToSpeaker(outputs: [.headphones]))
		XCTAssertFalse(CallAssistAlerter.shouldRouteToSpeaker(outputs: [.carAudio]))
		XCTAssertFalse(CallAssistAlerter.shouldRouteToSpeaker(outputs: [.builtInReceiver, .bluetoothA2DP]))
		XCTAssertFalse(CallAssistAlerter.shouldRouteToSpeaker(outputs: []))
	}
}
