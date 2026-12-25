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
@testable import LinphoneApp

/// pn-prid redaction in the console and Crashlytics log sink (#39).
final class LogRedactionTests: XCTestCase {

	private let voip = "0a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f9"
	private let remote = "FFEEDDCCBBAA99887766554433221100FFEEDDCCBBAA99887766554433221100"

	func testContactHeaderTokensAreShortenedKeepingServiceTags() {
		let header = "Contact: <sip:1001@10.0.0.2:5061;transport=tls;pn-provider=apns;pn-param=ABCDE12345.org.linphone.phone.voip&remote;pn-prid=\(voip):voip&\(remote):remote>;+sip.instance=\"<urn:uuid:1>\""
		let redacted = Log.redactPushTokens(header)
		XCTAssertFalse(redacted.contains(voip))
		XCTAssertFalse(redacted.contains(remote))
		XCTAssertTrue(redacted.contains("pn-prid=0a1b2c3d...:voip&FFEEDDCC...:remote>"))
		XCTAssertTrue(redacted.contains("pn-param=ABCDE12345.org.linphone.phone.voip&remote;"), "Other parameters must be untouched")
		XCTAssertTrue(redacted.hasSuffix(";+sip.instance=\"<urn:uuid:1>\""))
	}

	func testMalformedPridWithoutServiceTagIsStillVisible() {
		// The #54 failure: no ":remote" tag. The shape must survive redaction.
		XCTAssertEqual(Log.redactPushTokens("pn-prid=\(remote);pn-param=x"), "pn-prid=FFEEDDCC...;pn-param=x")
	}

	func testEveryPridInTheMessageIsRedacted() {
		let message = "first pn-prid=\(remote):remote second PN-PRID=\(voip):voip"
		let redacted = Log.redactPushTokens(message)
		XCTAssertEqual(redacted, "first pn-prid=FFEEDDCC...:remote second PN-PRID=0a1b2c3d...:voip")
	}

	func testRedactionLengthBoundaryAndDelimiters() {
		// Parity with Android PushTokenRedactorTest (8-char untouched vs 9-char redacted, comma/quote delimiters)
		XCTAssertEqual(Log.redactPushTokens("pn-prid=12345678:remote"), "pn-prid=12345678:remote")
		XCTAssertEqual(Log.redactPushTokens("pn-prid=123456789:remote"), "pn-prid=12345678...:remote")
		XCTAssertEqual(Log.redactPushTokens("pn-prid=1234567890,next=1"), "pn-prid=12345678...,next=1")
		XCTAssertEqual(Log.redactPushTokens("\"pn-prid=1234567890\""), "\"pn-prid=12345678...\"")
	}

	func testShortValuesAndOtherMessagesAreUnchanged() {
		XCTAssertEqual(Log.redactPushTokens("pn-prid=abc:remote"), "pn-prid=abc:remote")
		XCTAssertEqual(Log.redactPushTokens("REGISTER sip:example.com SIP/2.0"), "REGISTER sip:example.com SIP/2.0")
		XCTAssertEqual(Log.redactPushTokens("sha256 \(remote)"), "sha256 \(remote)", "Hex outside pn-prid is not touched")
	}
}
