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

	func testValidExtensionsAndNumbersMoveRegardlessOfDomain() {
		// Dec 10 decision 4.1: digits in SIP field always save as phone numbers; malformed stay untouched.
		let result = LinphoneUtils.movePhoneNumbersOutOfSipEntries(
			sipAddresses: [
				"1001",
				"sip:1002@EXAMPLE.com",
				"1003@partner-pbx.example.com",
				"+12068588757@pbx.example.com.evil.net",
				"24253338358@example.com"
			],
			phoneNumbers: [],
			ownDomain: "example.com"
		)
		XCTAssertEqual(result.sipAddresses, ["24253338358@example.com"])
		XCTAssertEqual(result.phoneNumbers, ["1001", "1002", "1003", "+12068588757"])
	}

	private struct SharedVectors: Decodable {
		struct WireCase: Decodable {
			let input: String
			let expected: String
			let note: String?
		}
		struct DisplayCase: Decodable {
			let input: String
			let expected: String
		}
		struct SipFieldCase: Decodable {
			let input: String
			let expected_phone: String?
		}
		let wire_canonicalization: [WireCase]
		let us_display: [DisplayCase]
		let sip_field_4_1: [SipFieldCase]
	}

	private func loadSharedVectors() throws -> SharedVectors {
		let url = try XCTUnwrap(
			Bundle(for: ContactPhoneNumberTests.self).url(forResource: "numbers", withExtension: "json"),
			"Missing bundled shared numbers.json test vectors"
		)
		let data = try Data(contentsOf: url)
		return try JSONDecoder().decode(SharedVectors.self, from: data)
	}

	func testSharedWireCanonicalizationVectors() throws {
		let vectors = try loadSharedVectors()
		XCTAssertEqual(vectors.wire_canonicalization.count, 27)
		for entry in vectors.wire_canonicalization {
			XCTAssertEqual(WireNumberCanonicalizer.canonicalWire(entry.input), entry.expected, "Input: \(entry.input)")
		}
	}

	func testSharedUsDisplayVectorsAndSubtitleDeduplication() throws {
		let vectors = try loadSharedVectors()
		XCTAssertEqual(vectors.us_display.count, 8)
		for entry in vectors.us_display {
			XCTAssertEqual(PhoneNumberDisplayFormatter.formatForDisplay(entry.input), entry.expected, "Input: \(entry.input)")
		}
		XCTAssertEqual(PhoneNumberDisplayFormatter.subtitleUnderName(displayName: "Jane Doe", rawNumber: "sip:12068588757@sip.callpipe.com"), "(206) 858-8757")
		XCTAssertNil(PhoneNumberDisplayFormatter.subtitleUnderName(displayName: "(206) 858-8757", rawNumber: "12068588757"))
		XCTAssertNil(PhoneNumberDisplayFormatter.subtitleUnderName(displayName: "2068588757", rawNumber: "+12068588757"))
		XCTAssertNil(PhoneNumberDisplayFormatter.subtitleUnderName(displayName: "", rawNumber: "12068588757"))

		XCTAssertEqual(PhoneNumberDisplayFormatter.e164ForCallKit("sip:12068588757@sip.callpipe.com"), "+12068588757")
		XCTAssertEqual(PhoneNumberDisplayFormatter.e164ForCallKit("206-858-8757"), "+12068588757")
		XCTAssertEqual(PhoneNumberDisplayFormatter.e164ForCallKit("+447911123456"), "+447911123456")
		XCTAssertNil(PhoneNumberDisplayFormatter.e164ForCallKit("100"))
		XCTAssertNil(PhoneNumberDisplayFormatter.e164ForCallKit("alice@example.com"))
	}

	func testSharedSipField41Vectors() throws {
		let vectors = try loadSharedVectors()
		XCTAssertEqual(vectors.sip_field_4_1.count, 6)
		for entry in vectors.sip_field_4_1 {
			let moved = LinphoneUtils.movePhoneNumbersOutOfSipEntries(
				sipAddresses: [entry.input],
				phoneNumbers: [],
				ownDomain: "pbx.example.com"
			)
			XCTAssertEqual(
				moved.phoneNumbers.first,
				entry.expected_phone,
				"Shared sip_field_4_1 vector failed for input: \(entry.input)"
			)
		}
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
