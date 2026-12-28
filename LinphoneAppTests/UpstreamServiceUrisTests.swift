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

/// Mirrors `UpstreamServiceUrisTest.kt` on Android.
final class UpstreamServiceUrisTests: XCTestCase {
	func testReadsTheHostOfSipUris() {
		XCTAssertEqual(UpstreamServiceUris.sipUriDomain("sips:rls@sip.linphone.org"), "sip.linphone.org")
		XCTAssertEqual(UpstreamServiceUris.sipUriDomain("sip:conference-factory@sip.linphone.org;transport=tls"), "sip.linphone.org")
		XCTAssertEqual(UpstreamServiceUris.sipUriDomain("<sip:flexisip.example.com:5061;transport=tls>"), "flexisip.example.com")
		XCTAssertEqual(UpstreamServiceUris.sipUriDomain("sip:x@[2001:db8::1]:5060"), "[2001:db8::1]")
		XCTAssertNil(UpstreamServiceUris.sipUriDomain(""))
		XCTAssertNil(UpstreamServiceUris.sipUriDomain(nil))
	}

	func testUpstreamDomainsOnly() {
		XCTAssertTrue(UpstreamServiceUris.isUpstreamDomain("sip.linphone.org"))
		XCTAssertTrue(UpstreamServiceUris.isUpstreamDomain("LINPHONE.ORG."))
		XCTAssertFalse(UpstreamServiceUris.isUpstreamDomain("notlinphone.org"))
		XCTAssertFalse(UpstreamServiceUris.isUpstreamDomain("linphone.org.example.com"))
		XCTAssertFalse(UpstreamServiceUris.isUpstreamDomain(nil))
	}

	func testDropsUnlessAnAccountIsUpstream() {
		let pbx: [String?] = ["northshoreseniorcenter.sip.callpipe.com"]
		XCTAssertTrue(UpstreamServiceUris.shouldDrop("sip.linphone.org", accountDomains: pbx))
		XCTAssertTrue(UpstreamServiceUris.shouldDrop("sip.linphone.org", accountDomains: []))
		XCTAssertFalse(UpstreamServiceUris.shouldDrop("sip.linphone.org", accountDomains: pbx + ["sip.linphone.org"]))
		XCTAssertFalse(UpstreamServiceUris.shouldDrop("flexisip.callpipe.com", accountDomains: pbx))
		XCTAssertFalse(UpstreamServiceUris.shouldDrop(nil, accountDomains: pbx))
	}
}
