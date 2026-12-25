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

/// Mirrors `AutoLogUploadPolicyTest.kt` on Android.
final class AutoLogUploadPolicyTests: XCTestCase {
	private let own = "https://example.sip.callpipe.com/app/linphone/log-upload.php?token=0123456789abcdef0123456789abcdef"

	func testEnabledOnlyWhenProvisionedNotDisabledAndOwnServer() {
		XCTAssertTrue(AutoLogUploadPolicy.isEnabled(provisioned: true, userDisabled: false, serverUrl: own))
		XCTAssertFalse(AutoLogUploadPolicy.isEnabled(provisioned: false, userDisabled: false, serverUrl: own))
		XCTAssertFalse(AutoLogUploadPolicy.isEnabled(provisioned: true, userDisabled: true, serverUrl: own))
		XCTAssertFalse(AutoLogUploadPolicy.isEnabled(provisioned: true, userDisabled: false, serverUrl: nil))
		XCTAssertFalse(AutoLogUploadPolicy.isEnabled(provisioned: true, userDisabled: false, serverUrl: ""))
		XCTAssertFalse(AutoLogUploadPolicy.isEnabled(provisioned: true, userDisabled: false,
			serverUrl: "https://files.linphone.org:443/http-file-transfer-server/hft.php"))
	}

	func testRecognisesUpstreamServerOnly() {
		for url in ["https://files.linphone.org/http-file-transfer-server/hft.php",
					"https://files.linphone.org:443/http-file-transfer-server/hft.php",
					"https://linphone.org/x"] {
			XCTAssertTrue(AutoLogUploadPolicy.isUpstreamServer(url), url)
		}
		for url in [nil, "", own, "https://linphone.org.example.com/x", "https://notlinphone.org/x",
					"ftp://files.linphone.org/x", "not a url"] {
			XCTAssertFalse(AutoLogUploadPolicy.isUpstreamServer(url), url ?? "nil")
		}
	}

	func testOwnServerMustUseHttps() {
		XCTAssertTrue(AutoLogUploadPolicy.isOwnServer(own))
		XCTAssertFalse(AutoLogUploadPolicy.isOwnServer(own.replacingOccurrences(of: "https://", with: "http://")))
		XCTAssertTrue(AutoLogUploadPolicy.isUpstreamServer("http://files.linphone.org/http-file-transfer-server/hft.php"))
	}

	func testLargeLogsWaitForWifi() {
		XCTAssertTrue(AutoLogUploadPolicy.mayUploadNow(unmetered: true, logBytes: 50 * 1024 * 1024))
		XCTAssertTrue(AutoLogUploadPolicy.mayUploadNow(unmetered: false, logBytes: 0))
		XCTAssertTrue(AutoLogUploadPolicy.mayUploadNow(unmetered: false, logBytes: AutoLogUploadPolicy.smallLogBytes - 1))
		XCTAssertFalse(AutoLogUploadPolicy.mayUploadNow(unmetered: false, logBytes: AutoLogUploadPolicy.smallLogBytes))
	}

	func testDailyUploadDueAfterTwentyHours() {
		let now: TimeInterval = 1_800_000_000
		XCTAssertTrue(AutoLogUploadPolicy.isDailyUploadDue(lastSuccess: 0, now: now))
		XCTAssertTrue(AutoLogUploadPolicy.isDailyUploadDue(lastSuccess: now - AutoLogUploadPolicy.dailyRecentEnough, now: now))
		XCTAssertFalse(AutoLogUploadPolicy.isDailyUploadDue(lastSuccess: now - 60, now: now))
		XCTAssertTrue(AutoLogUploadPolicy.isDailyUploadDue(lastSuccess: now + 60, now: now))
	}

	func testBackoffDoublesFromFifteenMinutesUpToSixHours() {
		XCTAssertEqual(AutoLogUploadPolicy.backoff(failures: 0), 0)
		XCTAssertEqual(AutoLogUploadPolicy.backoff(failures: 1), 15 * 60)
		XCTAssertEqual(AutoLogUploadPolicy.backoff(failures: 2), 30 * 60)
		XCTAssertEqual(AutoLogUploadPolicy.backoff(failures: 5), 4 * 3600)
		XCTAssertEqual(AutoLogUploadPolicy.backoff(failures: 6), 6 * 3600)
		XCTAssertEqual(AutoLogUploadPolicy.backoff(failures: 100), 6 * 3600)
	}

	func testBackingOffOnlyWithinTheWait() {
		let now: TimeInterval = 1_800_000_000
		XCTAssertFalse(AutoLogUploadPolicy.isBackingOff(failures: 0, lastFailure: now - 1, now: now))
		XCTAssertTrue(AutoLogUploadPolicy.isBackingOff(failures: 1, lastFailure: now - 60, now: now))
		XCTAssertFalse(AutoLogUploadPolicy.isBackingOff(failures: 1, lastFailure: now - 15 * 60, now: now))
		XCTAssertTrue(AutoLogUploadPolicy.isBackingOff(failures: 3, lastFailure: now - 50 * 60, now: now))
		XCTAssertFalse(AutoLogUploadPolicy.isBackingOff(failures: 3, lastFailure: 0, now: now))
		// a clock moved back ends the wait
		XCTAssertFalse(AutoLogUploadPolicy.isBackingOff(failures: 3, lastFailure: now + 60, now: now))
	}
}
