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

/// android #36: digits typed in a SIP address field become a phone number, and the
/// +1 / 11-digit / 10-digit spellings of a number find the same contact.
final class ContactPhoneNumberTests: XCTestCase {

	func testPhoneNumberFromSipEntry() {
		XCTAssertEqual(LinphoneUtils.phoneNumberFromSipEntry("4253338358"), "4253338358")
		XCTAssertEqual(LinphoneUtils.phoneNumberFromSipEntry("sip:+1 425-333-8358@example.com"), "+14253338358")
		XCTAssertEqual(LinphoneUtils.phoneNumberFromSipEntry("(425) 333.8358@example.com"), "4253338358")
		XCTAssertEqual(LinphoneUtils.phoneNumberFromSipEntry("SIP:1001@pbx.example.com"), "1001")
		XCTAssertEqual(LinphoneUtils.phoneNumberFromSipEntry("sips:14253338358@example.com"), "14253338358")
	}

	func testNonNumbersStaySipAddresses() {
		XCTAssertNil(LinphoneUtils.phoneNumberFromSipEntry("alice@example.com"))
		XCTAssertNil(LinphoneUtils.phoneNumberFromSipEntry("sip:alice@example.com"))
		XCTAssertNil(LinphoneUtils.phoneNumberFromSipEntry("*9664"))
		XCTAssertNil(LinphoneUtils.phoneNumberFromSipEntry(""))
		XCTAssertNil(LinphoneUtils.phoneNumberFromSipEntry("+"))
		XCTAssertNil(LinphoneUtils.phoneNumberFromSipEntry("sip:@example.com"))
		XCTAssertNil(LinphoneUtils.phoneNumberFromSipEntry("1-800-FLOWERS"))
	}

	func testNanpVariants() {
		XCTAssertEqual(LinphoneUtils.nanpPhoneNumberVariants("+14253338358"), ["14253338358", "4253338358"])
		XCTAssertEqual(LinphoneUtils.nanpPhoneNumberVariants("14253338358"), ["+14253338358", "4253338358"])
		XCTAssertEqual(LinphoneUtils.nanpPhoneNumberVariants("4253338358"), ["+14253338358", "14253338358"])
		XCTAssertEqual(LinphoneUtils.nanpPhoneNumberVariants("1001"), [])
		XCTAssertEqual(LinphoneUtils.nanpPhoneNumberVariants("+447911123456"), [])
		XCTAssertEqual(LinphoneUtils.nanpPhoneNumberVariants("*9664"), [])
	}

	func testPhoneNumbersMatch() {
		XCTAssertTrue(LinphoneUtils.phoneNumbersMatch("(425) 333-8358", "+14253338358"))
		XCTAssertTrue(LinphoneUtils.phoneNumbersMatch("1-425-333-8358", "4253338358"))
		XCTAssertTrue(LinphoneUtils.phoneNumbersMatch("1001", "1001"))
		XCTAssertFalse(LinphoneUtils.phoneNumbersMatch("4253338358", "4253338359"))
		XCTAssertFalse(LinphoneUtils.phoneNumbersMatch("", "4253338358"))
	}

	func testSipEntriesWithDigitsMoveToPhoneNumbers() {
		let result = LinphoneUtils.movePhoneNumbersOutOfSipEntries(
			sipAddresses: ["4253338359@example.com", "alice@example.com", ""],
			phoneNumbers: ["+1 425 333 8358", ""],
			ownDomain: "example.com"
		)
		XCTAssertEqual(result.sipAddresses, ["alice@example.com", ""])
		XCTAssertEqual(result.phoneNumbers, ["+1 425 333 8358", "", "4253338359"])
	}

	func testMovedNumbersAreNotDuplicated() {
		let result = LinphoneUtils.movePhoneNumbersOutOfSipEntries(
			sipAddresses: ["sip:14253338358@example.com", "4253338358"],
			phoneNumbers: ["(425) 333-8358"],
			ownDomain: "example.com"
		)
		XCTAssertEqual(result.sipAddresses, [])
		XCTAssertEqual(result.phoneNumbers, ["(425) 333-8358"])
	}

	func testExtensionsMoveOnlyOnTheOwnDomain() {
		let result = LinphoneUtils.movePhoneNumbersOutOfSipEntries(
			sipAddresses: ["1001", "sip:1002@EXAMPLE.com", "1003@partner-pbx.example.com"],
			phoneNumbers: [],
			ownDomain: "example.com"
		)
		XCTAssertEqual(result.sipAddresses, ["1003@partner-pbx.example.com"])
		XCTAssertEqual(result.phoneNumbers, ["1001", "1002"])
	}

	func testPhoneNumbersMoveFromAnyDomain() {
		let result = LinphoneUtils.movePhoneNumbersOutOfSipEntries(
			sipAddresses: ["4253338358@otherprovider.com", "sip:+447911123456@otherprovider.com"],
			phoneNumbers: [],
			ownDomain: "example.com"
		)
		XCTAssertEqual(result.sipAddresses, [])
		XCTAssertEqual(result.phoneNumbers, ["4253338358", "+447911123456"])
	}

	func testPhoneNumberShape() {
		XCTAssertTrue(LinphoneUtils.isPhoneNumberShape("4253338358"))
		XCTAssertTrue(LinphoneUtils.isPhoneNumberShape("14253338358"))
		XCTAssertTrue(LinphoneUtils.isPhoneNumberShape("+14253338358"))
		XCTAssertTrue(LinphoneUtils.isPhoneNumberShape("+447911123456"))
		XCTAssertFalse(LinphoneUtils.isPhoneNumberShape("1001"))
		XCTAssertFalse(LinphoneUtils.isPhoneNumberShape("24253338358"))
		XCTAssertFalse(LinphoneUtils.isPhoneNumberShape("+1234567"))
		XCTAssertFalse(LinphoneUtils.isPhoneNumberShape("+1234567890123456"))
	}
}
