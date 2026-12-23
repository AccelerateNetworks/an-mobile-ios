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

/// Regression tests for post-registration `pn-prid` validation, redaction, & bounded self-heal (#54).
final class PushPridValidatorTests: XCTestCase {
	private let voipHex = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	private let remoteHex = "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210"

	func testValidDualAndSingleServicePridsPass() {
		let dual = "\(voipHex):voip&\(remoteHex):remote"
		XCTAssertEqual(PushPridValidator.validate(dual, requireVoip: true, requireRemote: true), .valid)
		XCTAssertEqual(PushPridValidator.validate("\(remoteHex):remote&\(voipHex):voip", requireVoip: true, requireRemote: true), .valid)
		XCTAssertEqual(PushPridValidator.validate("\(voipHex):voip", requireVoip: true, requireRemote: false), .valid)
		XCTAssertEqual(PushPridValidator.validate("\(remoteHex):remote", requireVoip: false, requireRemote: true), .valid)
	}

	func testFieldBugMissingRemoteServiceTagIsRejectedAndRemoteHealable() {
		// Exact malformed form seen in the field (#54): `<voip>:voip&<remote>` without `:remote`
		let malformed = "\(voipHex):voip&\(remoteHex)"
		let result = PushPridValidator.validate(malformed, requireVoip: true, requireRemote: true)
		XCTAssertFalse(result.isValid)
		XCTAssertTrue(result.isRemoteHealEligible)
		XCTAssertEqual(
			result,
			.malformed(reason: "segment 1 of 2 missing ':service' tag (len=\(remoteHex.count))", remoteHealEligible: true)
		)
	}

	func testMalformedSyntaxUppercaseDuplicateAndShortTokensAreRejectedWithoutLeakingRawText() {
		XCTAssertFalse(PushPridValidator.validate(nil, requireVoip: true, requireRemote: true).isValid)
		XCTAssertFalse(PushPridValidator.validate("", requireVoip: true, requireRemote: true).isValid)
		XCTAssertFalse(PushPridValidator.validate("\(voipHex):voip&").isValid)
		// Uppercase service tag must be rejected
		let uppercase = PushPridValidator.validate("\(voipHex):VOIP")
		XCTAssertFalse(uppercase.isValid)
		XCTAssertFalse(uppercase.failureDescription?.contains("VOIP") ?? false)
		// Duplicate service tag must be rejected
		let duplicate = PushPridValidator.validate("\(voipHex):voip&\(remoteHex):voip")
		XCTAssertFalse(duplicate.isValid)
		// Truncated / odd-length hex token must be rejected
		XCTAssertFalse(PushPridValidator.validate("abcdef:remote").isValid)
		XCTAssertFalse(PushPridValidator.validate("\(voipHex.dropLast()):voip").isValid)
		// Unknown tag containing a raw secret token must NEVER leak into failureDescription
		let leakedTag = PushPridValidator.validate("\(voipHex):\(remoteHex)")
		XCTAssertFalse(leakedTag.isValid)
		XCTAssertFalse(leakedTag.isRemoteHealEligible)
		XCTAssertFalse(leakedTag.failureDescription?.contains(remoteHex) ?? false)
		XCTAssertFalse(leakedTag.failureDescription?.contains(voipHex) ?? false)
	}

	func testRedactForLogNeverLeaksTokensEvenWithWhitespaceCommasQuotesOrUnknownTags() {
		let validRedacted = PushPridValidator.redactForLog("\(voipHex):voip&\(remoteHex):remote")
		XCTAssertEqual(validRedacted, "pn-prid=0123...cdef(len=64):voip&fedc...3210(len=64):remote")
		XCTAssertFalse(validRedacted.contains(voipHex))
		XCTAssertFalse(validRedacted.contains(remoteHex))

		// Malformed `<hex>:<hex>` must redact BOTH sides
		let colonSecret = PushPridValidator.redactForLog("\(voipHex):\(remoteHex)")
		XCTAssertFalse(colonSecret.contains(voipHex))
		XCTAssertFalse(colonSecret.contains(remoteHex))
		XCTAssertTrue(colonSecret.contains(":<tag:len=64>"))

		// Malformed with whitespace, comma, and quotes must leak zero characters of token tail
		let adversarial = "\(voipHex) ,\"\(remoteHex)\""
		let advRedacted = PushPridValidator.redactForLog(adversarial)
		XCTAssertEqual(advRedacted, "pn-prid=<redacted:len=\(adversarial.count)>")
		XCTAssertFalse(advRedacted.contains("0123"))
		XCTAssertFalse(advRedacted.contains("fedc"))
		XCTAssertFalse(advRedacted.contains(remoteHex))
	}

	func testIncompleteWhenRequiredServiceMissing() {
		let missingRemote = PushPridValidator.validate("\(voipHex):voip", requireVoip: true, requireRemote: true)
		XCTAssertEqual(missingRemote, .incomplete(missingServices: ["remote"]))
		XCTAssertTrue(missingRemote.isRemoteHealEligible)

		let missingVoip = PushPridValidator.validate("\(remoteHex):remote", requireVoip: true, requireRemote: true)
		XCTAssertEqual(missingVoip, .incomplete(missingServices: ["voip"]))
		XCTAssertFalse(missingVoip.isRemoteHealEligible)
	}

	func testMissingVoipOnlyNeverTriggersRemoteTokenSelfHeal() {
		let coordinator = PushPridHealCoordinator()
		coordinator.beginCoreStartCycle()
		coordinator.recordRemoteTokenForwarded(remoteHex)

		let action = coordinator.evaluate(
			accountKey: "sip:101@pbx",
			prid: "\(remoteHex):remote",
			voipAllowed: true,
			remoteAllowed: true,
			pushEnabled: true,
			hasAnyKnownToken: true
		)
		XCTAssertEqual(
			action,
			.logOnly(
				reason: "incomplete pn-prid (missing service tags: voip)",
				forwardedInCycle: true
			)
		)
	}

	func testColdStartEmptyPridWithNoTokensOrPushDisabledIsIgnored() {
		let coordinator = PushPridHealCoordinator()
		coordinator.beginCoreStartCycle()

		// Cold-start window before APNs/PushKit returns any token: no false alarm, no extra REGISTER
		XCTAssertEqual(
			coordinator.evaluate(
				accountKey: "sip:101@pbx",
				prid: nil,
				voipAllowed: true,
				remoteAllowed: true,
				pushEnabled: true,
				hasAnyKnownToken: false
			),
			.none
		)
		XCTAssertEqual(
			coordinator.evaluate(
				accountKey: "sip:101@pbx",
				prid: "",
				voipAllowed: true,
				remoteAllowed: true,
				pushEnabled: true,
				hasAnyKnownToken: false
			),
			.none
		)

		// Global push disabled must always be ignored even with a malformed prid & known token
		coordinator.recordRemoteTokenForwarded(remoteHex)
		XCTAssertEqual(
			coordinator.evaluate(
				accountKey: "sip:101@pbx",
				prid: "\(voipHex):voip&\(remoteHex)",
				voipAllowed: true,
				remoteAllowed: true,
				pushEnabled: false,
				hasAnyKnownToken: true
			),
			.none
		)
	}

	func testCoordinatorLogsOnlyWhenNoTokenKnownAndDeduplicatesWithinCycle() {
		let coordinator = PushPridHealCoordinator()
		coordinator.beginCoreStartCycle()
		let malformed = "\(voipHex):voip&\(remoteHex)"

		let first = coordinator.evaluate(accountKey: "sip:101@pbx", prid: malformed, voipAllowed: true, remoteAllowed: true)
		XCTAssertEqual(
			first,
			.logOnly(
				reason: "malformed pn-prid (segment 1 of 2 missing ':service' tag (len=64))",
				forwardedInCycle: false
			)
		)

		// Repeated Ok notifications for the same broken value in the same cycle do not spam logs
		let second = coordinator.evaluate(accountKey: "sip:101@pbx", prid: malformed, voipAllowed: true, remoteAllowed: true)
		XCTAssertEqual(second, .none)
	}

	func testCoordinatorSelfHealsOnceLogsUnhealedOnceAndResetsOnNewStart() {
		let coordinator = PushPridHealCoordinator()
		coordinator.beginCoreStartCycle()
		coordinator.recordRemoteTokenForwarded(remoteHex)

		let malformed = "\(voipHex):voip&\(remoteHex)"
		let expectedReason = "malformed pn-prid (segment 1 of 2 missing ':service' tag (len=64))"

		let first = coordinator.evaluate(accountKey: "sip:101@pbx", prid: malformed, voipAllowed: true, remoteAllowed: true)
		XCTAssertEqual(
			first,
			.reapplyRemoteTokenAndRefresh(
				token: remoteHex,
				reason: expectedReason,
				forwardedInCycle: true
			)
		)

		// Second Ok with the same bad prid logs once that the heal did not clear it (never loops REGISTERs)
		let second = coordinator.evaluate(accountKey: "sip:101@pbx", prid: malformed, voipAllowed: true, remoteAllowed: true)
		XCTAssertEqual(second, .logHealDidNotClear(reason: expectedReason, forwardedInCycle: true))

		// Third Ok in same cycle is silent
		let third = coordinator.evaluate(accountKey: "sip:101@pbx", prid: malformed, voipAllowed: true, remoteAllowed: true)
		XCTAssertEqual(third, .none)

		// Fresh core start cycle allows one new remediation attempt with the retained token
		coordinator.beginCoreStartCycle()
		let afterRestart = coordinator.evaluate(accountKey: "sip:101@pbx", prid: malformed, voipAllowed: true, remoteAllowed: true)
		XCTAssertEqual(
			afterRestart,
			.reapplyRemoteTokenAndRefresh(
				token: remoteHex,
				reason: expectedReason,
				forwardedInCycle: false
			)
		)
	}

	func testCoordinatorIgnoresAccountsWithPushDisabledAndValidPrids() {
		let coordinator = PushPridHealCoordinator()
		coordinator.beginCoreStartCycle()
		coordinator.recordRemoteTokenForwarded(remoteHex)

		XCTAssertEqual(
			coordinator.evaluate(accountKey: "sip:101@pbx", prid: nil, voipAllowed: false, remoteAllowed: false),
			.none
		)
		XCTAssertEqual(
			coordinator.evaluate(
				accountKey: "sip:101@pbx",
				prid: "\(voipHex):voip&\(remoteHex):remote",
				voipAllowed: true,
				remoteAllowed: true
			),
			.none
		)
	}
}
