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
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program. If not, see <http://www.gnu.org/licenses/>.
 */

import XCTest
@testable import LinphoneApp

/// The share extension opens the app with a scheme only our app registers (other Linphone apps register
/// linphone-message, so iOS could open one of them instead).
final class ShareSchemeTests: XCTestCase {

	func testAppRegistersShareScheme() {
		let types = Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]] ?? []
		let schemes = types.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
		XCTAssertTrue(schemes.contains(URIHandler.shareScheme))
		XCTAssertEqual(URIHandler.shareScheme, "com.acceleratenetworks.mobile.share")
	}

	func testSharedExtensionURLs() {
		XCTAssertTrue(URIHandler.isSharedExtensionURL(URL(string: "com.acceleratenetworks.mobile.share://compose?text=hi")!))
		XCTAssertTrue(URIHandler.isSharedExtensionURL(URL(string: "com.acceleratenetworks.mobile.share:///private/var/a.jpg")!))
		// from builds before the scheme change
		XCTAssertTrue(URIHandler.isSharedExtensionURL(URL(string: "linphone-message:///private/var/a.jpg")!))
		XCTAssertFalse(URIHandler.isSharedExtensionURL(URL(string: "linphone-config://pbx.example.com/p")!))
		XCTAssertFalse(URIHandler.isSharedExtensionURL(URL(string: "sip:101@example.com")!))
	}
}
