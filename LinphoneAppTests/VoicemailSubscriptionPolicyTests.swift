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

final class VoicemailSubscriptionPolicyTests: XCTestCase {
	private let me = "sip:105@example.invalid"

	private func decide(foreground: Bool = true, coreOn: Bool = true, account: String? = "sip:105@example.invalid",
						registered: Bool = true, sdkMwi: Bool = false, subscribed: String? = nil,
						reconnected: Bool = false) -> VoicemailSubscriptionPolicy.Action {
		VoicemailSubscriptionPolicy.decide(foreground: foreground, coreOn: coreOn, accountIdentity: account,
										   accountRegistered: registered, sdkMwiConfigured: sdkMwi,
										   subscribedIdentity: subscribed, reconnected: reconnected)
	}

	func testSubscribesInTheForegroundOnceRegistered() {
		XCTAssertEqual(decide(), .subscribe)
		XCTAssertEqual(decide(registered: false), .none)
		XCTAssertEqual(decide(subscribed: me), .none)
	}

	func testNeverSubscribesInTheBackground() {
		// a push or background launch: the UI never came to the foreground
		XCTAssertEqual(decide(foreground: false), .none)
		XCTAssertEqual(decide(foreground: false, registered: false), .none)
	}

	func testUnsubscribesWhenGoingToTheBackgroundOrTheCoreStops() {
		XCTAssertEqual(decide(foreground: false, subscribed: me), .unsubscribe)
		XCTAssertEqual(decide(coreOn: false, subscribed: me), .unsubscribe)
		XCTAssertEqual(decide(foreground: false, registered: false, subscribed: me), .unsubscribe)
	}

	func testLeavesItToTheSdkWhenTheAccountHasAnMwiServer() {
		XCTAssertEqual(decide(sdkMwi: true), .none)
		XCTAssertEqual(decide(sdkMwi: true, subscribed: me), .unsubscribe)
	}

	func testFollowsTheDefaultAccount() {
		XCTAssertEqual(decide(account: "sip:106@example.invalid", subscribed: me), .resubscribe)
		XCTAssertEqual(decide(account: "sip:106@example.invalid", registered: false, subscribed: me), .unsubscribe)
		XCTAssertEqual(decide(account: nil, subscribed: me), .unsubscribe)
		XCTAssertEqual(decide(account: ""), .none)
	}

	func testStartsOverAfterALostConnection() {
		XCTAssertEqual(decide(subscribed: me, reconnected: true), .resubscribe)
		XCTAssertEqual(decide(reconnected: true), .subscribe)
	}

	func testCountCacheIsPerAccountAndSurvivesARelaunch() {
		let suite = "VoicemailCountCacheTests.\(UUID().uuidString)"
		let defaults = UserDefaults(suiteName: suite)!
		defer { defaults.removePersistentDomain(forName: suite) }
		XCTAssertNil(VoicemailCountCache(defaults: defaults).load(identity: me))
		VoicemailCountCache(defaults: defaults).save(3, identity: me)
		VoicemailCountCache(defaults: defaults).save(0, identity: "sip:106@example.invalid")
		XCTAssertEqual(VoicemailCountCache(defaults: defaults).load(identity: me), 3)
		XCTAssertEqual(VoicemailCountCache(defaults: defaults).load(identity: "sip:106@example.invalid"), 0)
		VoicemailCountCache(defaults: defaults).save(-2, identity: me)
		XCTAssertEqual(VoicemailCountCache(defaults: defaults).load(identity: me), 0)
		VoicemailCountCache(defaults: defaults).save(1, identity: "")
		XCTAssertNil(VoicemailCountCache(defaults: defaults).load(identity: ""))
	}

	func testVoicemailExpiresStaysUnderTheNonceLifetime() {
		// the PBX takes a nonce for 900 s after its last use on the app profile; refreshes go at 90 %
		XCTAssertLessThan(CoreContext.voicemailSubscribeExpires, 900)
	}

	private func mwi(_ body: String) -> MessageWaitingIndication? {
		guard let content = try? Factory.Instance.createContent() else { return nil }
		content.type = "application"
		content.subtype = "simple-message-summary"
		content.utf8Text = body
		return try? Factory.Instance.createMessageWaitingIndicationFromContent(content: content)
	}

	func testThePbxFirstAnswerCarriesNoCount() {
		// the PBX's NOTIFY right after a SUBSCRIBE: the app keeps its last count for it
		let first = mwi("Messages-Waiting: no\r\nMessage-Account: sip:105@example.invalid\r\n\r\n")
		XCTAssertNotNil(first)
		XCTAssertEqual(first?.hasMessageWaiting(), false)
		XCTAssertEqual(first?.summaries.count, 0)
	}

	func testAllReadCarriesACount() {
		// a real update after the last new message is heard: the app shows no banner
		let allRead = mwi("Messages-Waiting: no\r\nMessage-Account: sip:105@example.invalid\r\nVoice-Message: 0/2 (0/0)\r\n")
		XCTAssertEqual(allRead?.hasMessageWaiting(), false)
		XCTAssertEqual(allRead?.summaries.count, 1)
		XCTAssertEqual(allRead?.summaries.first?.nbNew, 0)
	}
}
