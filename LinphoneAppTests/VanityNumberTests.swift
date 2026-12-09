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

final class VanityNumberTests: XCTestCase {

	func testVanityNumbersBecomeDigits() {
		XCTAssertEqual(LinphoneUtils.vanityNumberToDigits("1 800 xfinity"), "18009346489")
		XCTAssertEqual(LinphoneUtils.vanityNumberToDigits("1-800-FLOWERS"), "18003569377")
		XCTAssertEqual(LinphoneUtils.vanityNumberToDigits("+1 (800) FLOWERS"), "+18003569377")
		XCTAssertEqual(LinphoneUtils.vanityNumberToDigits("800flowers"), "8003569377")
		XCTAssertEqual(LinphoneUtils.vanityNumberToDigits("425-555-CATS"), "4255552287")
	}

	func testInputsWithoutTheNanpVanityShapeAreLeftAlone() {
		XCTAssertNil(LinphoneUtils.vanityNumberToDigits("3dprinters"))
		XCTAssertNil(LinphoneUtils.vanityNumberToDigits("2fast4u"))
		XCTAssertNil(LinphoneUtils.vanityNumberToDigits("1-800-MATTRESS"))
		XCTAssertNil(LinphoneUtils.vanityNumberToDigits("+1 (425) GO-CATS"))
		XCTAssertNil(LinphoneUtils.vanityNumberToDigits("425CALL"))
		XCTAssertNil(LinphoneUtils.vanityNumberToDigits("1-180-FLOWERS"))
	}

	func testInputsWithoutLettersAreLeftAlone() {
		XCTAssertNil(LinphoneUtils.vanityNumberToDigits("4254997999"))
		XCTAssertNil(LinphoneUtils.vanityNumberToDigits("*9664"))
		XCTAssertNil(LinphoneUtils.vanityNumberToDigits(""))
	}

	func testNamesAndAddressesAreLeftAlone() {
		XCTAssertNil(LinphoneUtils.vanityNumberToDigits("alice"))
		XCTAssertNil(LinphoneUtils.vanityNumberToDigits("sip:1001@example.com"))
		XCTAssertNil(LinphoneUtils.vanityNumberToDigits("1001@example.com"))
		XCTAssertNil(LinphoneUtils.vanityNumberToDigits("1800café"))
	}
}
