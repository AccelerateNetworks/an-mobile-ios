/*
 * Copyright (c) 2026 Accelerate Networks.
 *
 * This file is part of linphone-iphone
 * (see https://www.linphone.org).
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

/// Cross-platform parity suite for iOS #64 / Android #43 (`ProvisioningUrlTest.kt`).
final class ProvisioningUrlTests: XCTestCase {

	func testHttpsAndFileUrlsAreAcceptedAsGiven() {
		XCTAssertEqual(
			ProvisioningUrl.parse("https://pbx.example.com/app/provision?token=AbC"),
			"https://pbx.example.com/app/provision?token=AbC"
		)
		XCTAssertEqual(
			ProvisioningUrl.parse("file:///var/mobile/linphonerc.xml"),
			"file:///var/mobile/linphonerc.xml"
		)
		XCTAssertEqual(
			ProvisioningUrl.parse("  https://pbx.example.com/x \n"),
			"https://pbx.example.com/x"
		)
	}

	func testConfigLinksBecomeHttpsOrFile() {
		XCTAssertEqual(
			ProvisioningUrl.parse("linphone-config://pbx.example.com/p?token=AbC"),
			"https://pbx.example.com/p?token=AbC"
		)
		XCTAssertEqual(
			ProvisioningUrl.parse("LINPHONE-CONFIG://pbx.example.com/p"),
			"https://pbx.example.com/p"
		)
		XCTAssertEqual(
			ProvisioningUrl.parse("linphone-config:https://pbx.example.com/p"),
			"https://pbx.example.com/p"
		)
		XCTAssertEqual(
			ProvisioningUrl.parse("linphone-config:file:///var/x.xml"),
			"file:///var/x.xml"
		)
		XCTAssertEqual(
			ProvisioningUrl.parse("//pbx.example.com/p"),
			"https://pbx.example.com/p"
		)
		// Deliberate cross-platform behavior documented in #64: left to fail at fetch
		XCTAssertEqual(
			ProvisioningUrl.parse("linphone-config://https://host/p"),
			"https://https://host/p"
		)
	}

	func testOnlyTheSchemeIsLowercased() {
		XCTAssertEqual(
			ProvisioningUrl.parse("HTTPS://PBX.example.com/P?token=AbC"),
			"https://PBX.example.com/P?token=AbC"
		)
		XCTAssertEqual(
			ProvisioningUrl.parse("linphone-config:HtTpS://pbx.example.com/p?Token=XyZ"),
			"https://pbx.example.com/p?Token=XyZ"
		)
	}

	func testOtherSchemesAndSchemelessInputAreRefused() {
		XCTAssertNil(ProvisioningUrl.parse("http://pbx.example.com/p"))
		XCTAssertNil(ProvisioningUrl.parse("linphone-config:http://pbx.example.com/p"))
		XCTAssertNil(ProvisioningUrl.parse("linphone-config:"))
		XCTAssertNil(ProvisioningUrl.parse("pbx.example.com/p"))
		XCTAssertNil(ProvisioningUrl.parse("ftp://pbx.example.com/p"))
		XCTAssertNil(ProvisioningUrl.parse(""))
	}

	func testFailureMessagesMapToToasts() {
		let https = "https://pbx.example.com/p"
		XCTAssertEqual(ProvisioningUrl.failureToast(for: "", uri: https), "Failed_uri_handler_config_failed")
		XCTAssertEqual(ProvisioningUrl.failureToast(for: "   ", uri: https), "Failed_uri_handler_config_failed")
		XCTAssertEqual(ProvisioningUrl.failureToast(for: "Bad URI", uri: https), "Failed_remote_provisioning_bad_uri")
		XCTAssertEqual(ProvisioningUrl.failureToast(for: "bad uri", uri: nil), "Failed_remote_provisioning_bad_uri")
		XCTAssertEqual(ProvisioningUrl.failureToast(for: "http error", uri: https), "Failed_remote_provisioning_network")
		XCTAssertEqual(ProvisioningUrl.failureToast(for: "HTTP IO error", uri: https), "Failed_remote_provisioning_network")
		XCTAssertEqual(ProvisioningUrl.failureToast(for: " http timeout ", uri: https), "Failed_remote_provisioning_timeout")
		XCTAssertEqual(ProvisioningUrl.failureToast(for: "http auth requested", uri: https), "Failed_remote_provisioning_auth")
		XCTAssertEqual(ProvisioningUrl.failureToast(for: "invalid request", uri: https), "Failed_remote_provisioning_invalid_request")
		XCTAssertEqual(ProvisioningUrl.failureToast(for: "invalid xml", uri: https), "Failed_remote_provisioning_invalid_config")
		XCTAssertEqual(ProvisioningUrl.failureToast(for: "Extra content at the end of the document", uri: https), "Failed_remote_provisioning_invalid_config")
	}

	func testUnreadableFileIsReportedAsSuchNotBadUri() {
		XCTAssertEqual(
			ProvisioningUrl.failureToast(for: "Bad URI", uri: "file:///var/mobile/missing.xml"),
			"Failed_remote_provisioning_file_unreadable"
		)
	}

	func testManualProvisioningUrlApplyButtonEnablement() {
		XCTAssertFalse(AccountLoginViewModel.canApplyProvisioningUrl("", inProgress: false))
		XCTAssertFalse(AccountLoginViewModel.canApplyProvisioningUrl("   \n\t ", inProgress: false))
		XCTAssertTrue(AccountLoginViewModel.canApplyProvisioningUrl("https://pbx.example.com/p", inProgress: false))
		XCTAssertFalse(AccountLoginViewModel.canApplyProvisioningUrl("https://pbx.example.com/p", inProgress: true))
		// Email copy-paste with surrounding whitespace/newlines parses cleanly
		XCTAssertEqual(
			ProvisioningUrl.parse("  \nhttps://pbx.example.com/provisioning/abc\r\n  "),
			"https://pbx.example.com/provisioning/abc"
		)
	}

	func testShowAssistantStaysMountedDuringProvisioningCoreRestart() {
		// Regression for #61 Must-Fix A: applyRemoteProvisioning stops the Core (coreIsStarted=false)
		// while accounts are empty; assistant must remain mounted so LoginFragment isn't torn down.
		XCTAssertTrue(
			CoreContext.shouldShowAssistant(
				coreIsStarted: false,
				accountsEmpty: true,
				codeScannerIsOpen: false,
				assistantProvisioningInProgress: true,
				displayProfileMode: false
			)
		)
		// Once provisioning creates an account, assistant dismisses even before progress clears
		XCTAssertFalse(
			CoreContext.shouldShowAssistant(
				coreIsStarted: true,
				accountsEmpty: false,
				codeScannerIsOpen: false,
				assistantProvisioningInProgress: true,
				displayProfileMode: false
			)
		)
		// Idle stopped Core with no provisioning/scanner open does not force assistant
		XCTAssertFalse(
			CoreContext.shouldShowAssistant(
				coreIsStarted: false,
				accountsEmpty: true,
				codeScannerIsOpen: false,
				assistantProvisioningInProgress: false,
				displayProfileMode: false
			)
		)
	}

	func testSameProvisioningUriIgnoresCosmeticDifferences() {
		XCTAssertTrue(CoreContext.sameProvisioningUri(nil, ""))
		XCTAssertTrue(CoreContext.sameProvisioningUri("https://A.example.com/p?x=1", "https://a.example.com/p?x=1"))
		XCTAssertTrue(CoreContext.sameProvisioningUri("https://a.example.com", "https://a.example.com/"))
		XCTAssertTrue(CoreContext.sameProvisioningUri(" https://a.example.com/p ", "https://a.example.com/p"))
		XCTAssertFalse(CoreContext.sameProvisioningUri("https://a.example.com/p?x=1", "https://a.example.com/p?x=2"))
		XCTAssertFalse(CoreContext.sameProvisioningUri("https://a.example.com/p", nil))
	}
}
