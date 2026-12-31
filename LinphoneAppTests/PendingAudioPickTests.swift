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


import XCTest
import linphonesw
@testable import LinphoneApp

final class PendingAudioPickTests: XCTestCase {
	private func dialing() -> PendingAudioPick {
		var pick = PendingAudioPick()
		pick.callStateChanged(outgoingBeforeAnswer: true)
		return pick
	}

	func testOutgoingStatesBeforeTheAnswer() {
		for state: Call.State in [.OutgoingInit, .OutgoingProgress, .OutgoingRinging, .OutgoingEarlyMedia] {
			XCTAssertTrue(PendingAudioPick.isOutgoingBeforeAnswer(state), "\(state)")
		}
		for state: Call.State in [.IncomingReceived, .IncomingEarlyMedia, .Connected, .StreamsRunning, .End, .Released] {
			XCTAssertFalse(PendingAudioPick.isOutgoingBeforeAnswer(state), "\(state)")
		}
	}

	func testSpeakerBeforeTheSessionIsHeldAndAppliedOnce() {
		var pick = dialing()
		XCTAssertTrue(pick.record(.speaker))
		XCTAssertEqual(pick.iconPick, .speaker)
		XCTAssertEqual(pick.sessionActivated(), .speaker)
		// applied: the session's route tells from now on
		XCTAssertNil(pick.iconPick)
		XCTAssertNil(pick.sessionActivated())
	}

	func testToggleBeforeTheSessionFollowsTheHeldPick() {
		var pick = dialing()
		// the route says earpiece until the session is active
		XCTAssertFalse(pick.speakerIsOn(routeHasSpeaker: false))
		XCTAssertTrue(pick.record(.speaker))
		XCTAssertTrue(pick.speakerIsOn(routeHasSpeaker: false))
		XCTAssertTrue(pick.record(.earpiece))
		XCTAssertFalse(pick.speakerIsOn(routeHasSpeaker: true))
		XCTAssertEqual(pick.sessionActivated(), .earpiece)
	}

	func testPickWithTheSessionActiveIsNotHeld() {
		var pick = dialing()
		_ = pick.sessionActivated()
		XCTAssertFalse(pick.record(.speaker))
		XCTAssertNil(pick.iconPick)
		XCTAssertTrue(pick.speakerIsOn(routeHasSpeaker: true))
		XCTAssertFalse(pick.speakerIsOn(routeHasSpeaker: false))
	}

	func testPickOutsideAnOutgoingCallIsNotHeld() {
		var pick = PendingAudioPick()
		XCTAssertFalse(pick.record(.speaker))
		XCTAssertNil(pick.iconPick)
	}

	func testAnswerBeforeTheSessionKeepsThePick() {
		var pick = dialing()
		XCTAssertTrue(pick.record(.speaker))
		pick.callStateChanged(outgoingBeforeAnswer: false)
		XCTAssertEqual(pick.iconPick, .speaker)
		XCTAssertEqual(pick.sessionActivated(), .speaker)
	}

	func testCallEndDropsThePick() {
		var pick = dialing()
		XCTAssertTrue(pick.record(.bluetooth))
		pick.reset()
		XCTAssertNil(pick.iconPick)
		XCTAssertNil(pick.sessionActivated())
	}

	func testNextCallAfterDeactivationHoldsAgain() {
		var pick = dialing()
		_ = pick.sessionActivated()
		pick.reset()
		pick.sessionDeactivated()
		pick.callStateChanged(outgoingBeforeAnswer: true)
		XCTAssertTrue(pick.record(.speaker))
		XCTAssertEqual(pick.iconPick, .speaker)
	}
}
