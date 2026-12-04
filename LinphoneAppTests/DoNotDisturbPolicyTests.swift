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

final class DoNotDisturbPolicyTests: XCTestCase {
	
	func testIncomingCallsRingWhenDoNotDisturbIsOff() {
		XCTAssertEqual(DoNotDisturbPolicy.incomingCallAction(doNotDisturb: false, state: .PushIncomingReceived), .ring)
		XCTAssertEqual(DoNotDisturbPolicy.incomingCallAction(doNotDisturb: false, state: .IncomingReceived), .ring)
	}
	
	func testPushIsReportedToCallKitAndEndedWhenDoNotDisturbIsOn() {
		XCTAssertEqual(DoNotDisturbPolicy.incomingCallAction(doNotDisturb: true, state: .PushIncomingReceived), .reportToCallKitAndEnd)
	}
	
	func testInviteIsDeclinedBusyWhenDoNotDisturbIsOn() {
		XCTAssertEqual(DoNotDisturbPolicy.incomingCallAction(doNotDisturb: true, state: .IncomingReceived), .declineBusy)
	}
	
	func testOtherCallStatesAreLeftAloneWhenDoNotDisturbIsOn() {
		let states: [Call.State] = [.OutgoingInit, .OutgoingProgress, .OutgoingRinging, .Connected, .StreamsRunning, .End, .Released]
		for state in states {
			XCTAssertEqual(DoNotDisturbPolicy.incomingCallAction(doNotDisturb: true, state: state), .ring, "state \(state)")
		}
	}
	
	func testMessagesAreSilentOnlyWhenDoNotDisturbIsOn() {
		XCTAssertTrue(DoNotDisturbPolicy.playsMessageSound(doNotDisturb: false))
		XCTAssertFalse(DoNotDisturbPolicy.playsMessageSound(doNotDisturb: true))
	}
	
	func testPreferenceDefaultsOffAndFollowsTheConfig() throws {
		// A fresh file each run, so the default is not hidden by an earlier run's value.
		let config = try XCTUnwrap(Config.newForSharedCore(
			appGroupId: Bundle.main.object(forInfoDictionaryKey: "APP_GROUP_NAME") as? String ?? "group.test",
			configFilename: "linphonerc-dnd-test-\(UUID().uuidString)",
			factoryConfigFilename: nil
		))
		let preferences = CorePreferences(config: config)
		XCTAssertFalse(preferences.doNotDisturb)
		
		preferences.doNotDisturb = true
		XCTAssertTrue(config.getBool(section: "app", key: "do_not_disturb", defaultValue: false))
		
		// Provisioning writes the config directly and does not call reloadFromConfig().
		config.setBool(section: "app", key: "do_not_disturb", value: false)
		XCTAssertFalse(preferences.doNotDisturb)
	}
}
