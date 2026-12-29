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

import AVFoundation
import XCTest
import linphonesw
@testable import LinphoneApp

/// Regression tests for iOS #73 (`sips:` leading colon from fixed `dropFirst(4)`)
/// and iOS #72 (in-place config reload on MDM removal keeps Core, factory defaults, and CorePreferences in sync).
final class SipSchemeAndConfigResetTests: XCTestCase {

	func testHasSipSchemeAndStripSipSchemeHandleSipSipsCaseAndNonSip() {
		XCTAssertTrue(LinphoneUtils.hasSipScheme("sip:+14253338358@pbx.example.com"))
		XCTAssertTrue(LinphoneUtils.hasSipScheme("sips:+14253338358@pbx.example.com"))
		XCTAssertTrue(LinphoneUtils.hasSipScheme("SIPS:12068588757@example.com"))
		XCTAssertTrue(LinphoneUtils.hasSipScheme("SIP:alice@example.com"))
		XCTAssertFalse(LinphoneUtils.hasSipScheme("+14253338358"))
		XCTAssertFalse(LinphoneUtils.hasSipScheme("1001"))
		XCTAssertFalse(LinphoneUtils.hasSipScheme(""))

		XCTAssertEqual(LinphoneUtils.stripSipScheme("sip:+14253338358@pbx.example.com"), "+14253338358@pbx.example.com")
		XCTAssertEqual(LinphoneUtils.stripSipScheme("sips:+14253338358@pbx.example.com"), "+14253338358@pbx.example.com")
		XCTAssertEqual(LinphoneUtils.stripSipScheme("SIPS:12068588757@example.com"), "12068588757@example.com")
		XCTAssertEqual(LinphoneUtils.stripSipScheme("SIP:alice@example.com"), "alice@example.com")
		XCTAssertEqual(LinphoneUtils.stripSipScheme("12068588757@example.com"), "12068588757@example.com")
		XCTAssertEqual(LinphoneUtils.stripSipScheme("1001"), "1001")
		XCTAssertEqual(LinphoneUtils.stripSipScheme(""), "")
		XCTAssertFalse(LinphoneUtils.stripSipScheme("sips:+14253338358@pbx.example.com").hasPrefix(":"))
	}

	func testStripSipSchemePreservesForeignDomainWithoutLeadingColon() throws {
		let sipsAddr = try Factory.Instance.createAddress(addr: "sips:+14253338358@other.example.com")
		let sipAddr = try Factory.Instance.createAddress(addr: "sip:12068588757@other.example.com")

		let strippedSips = LinphoneUtils.stripSipScheme(sipsAddr.asStringUriOnly())
		let strippedSip = LinphoneUtils.stripSipScheme(sipAddr.asStringUriOnly())

		XCTAssertEqual(strippedSips, "+14253338358@other.example.com")
		XCTAssertEqual(strippedSip, "12068588757@other.example.com")
		XCTAssertFalse(strippedSips.hasPrefix(":"))
	}

	func testReloadConfigInPlacePreservesSingleConfigFactoryKeysAndDropsStaleKeys() throws {
		// Isolated temp config files — never touches the live App Group linphonerc on test devices!
		let tempDir = FileManager.default.temporaryDirectory
			.appendingPathComponent("an-config-reset-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: tempDir) }

		let rcUrl = tempDir.appendingPathComponent("linphonerc")
		let factoryUrl = tempDir.appendingPathComponent("linphonerc-factory")

		try """
		[sip]
		use_cpim=1
		mtu=1300
		[app]
		override_key=from_factory
		""".write(to: factoryUrl, atomically: true, encoding: .utf8)

		try """
		[app]
		do_not_disturb=1
		stale_mdm_only=yes
		override_key=from_mdm
		[ui]
		hide_sip_addresses=0
		""".write(to: rcUrl, atomically: true, encoding: .utf8)

		let config = try Factory.Instance.createConfigWithFactory(path: rcUrl.path, factoryPath: factoryUrl.path)
		let prefs = CorePreferences(config: config)
		let core = try Factory.Instance.createCoreWithConfig(config: config, systemContext: nil)

		XCTAssertTrue(prefs.doNotDisturb)
		XCTAssertFalse(prefs.hideSipAddresses)
		XCTAssertEqual(config.getString(section: "app", key: "stale_mdm_only", defaultString: ""), "yes")
		XCTAssertEqual(config.getInt(section: "sip", key: "mtu", defaultValue: 0), 1300)

		// Simulate MDM removal replacing linphonerc with defaults on disk (#72)
		try AppServices.reloadConfigInPlace(
			config: config,
			preferences: prefs,
			userConfigPath: rcUrl.path,
			factoryConfigPath: factoryUrl.path
		) {
			try """
			[app]
			do_not_disturb=0
			override_key=from_user_default
			[ui]
			hide_sip_addresses=1
			""".write(to: rcUrl, atomically: true, encoding: .utf8)
		}

		// 1. Stale MDM-only key is gone
		XCTAssertEqual(config.getString(section: "app", key: "stale_mdm_only", defaultString: ""), "")
		// 2. Factory-only keys survive reload (lpconfig reload() alone would have wiped these!)
		XCTAssertEqual(config.getInt(section: "sip", key: "use_cpim", defaultValue: 0), 1)
		XCTAssertEqual(config.getInt(section: "sip", key: "mtu", defaultValue: 0), 1300)
		// 3. User config precedence over factory is preserved
		XCTAssertEqual(config.getString(section: "app", key: "override_key", defaultString: ""), "from_user_default")
		// 4. Reloaded defaults are reflected in BOTH Core's config and CorePreferences
		XCTAssertFalse(prefs.doNotDisturb)
		XCTAssertTrue(prefs.hideSipAddresses)
		XCTAssertEqual(core.config?.getBool(section: "app", key: "do_not_disturb", defaultValue: true), false)

		// 5. Writes through CorePreferences remain visible to Core (single Config instance, no split-brain!)
		prefs.doNotDisturb = true
		XCTAssertEqual(core.config?.getBool(section: "app", key: "do_not_disturb", defaultValue: false), true)

		// 6. Writes to Core's config remain visible to CorePreferences after reloadFromConfig()
		core.config?.setBool(section: "ui", key: "hide_sip_addresses", value: false)
		prefs.reloadFromConfig()
		XCTAssertFalse(prefs.hideSipAddresses)
	}

	// MARK: - #29 / #8: Legacy Belledonne update-check URL migration & Help button gating

	func testMigrateLegacyUpdateCheckServerUrlReplacesUpstreamUrls() throws {
		let dir = FileManager.default.temporaryDirectory
			.appendingPathComponent("an-update-url-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: dir) }

		let rcUrl = dir.appendingPathComponent("linphonerc")
		try "".write(to: rcUrl, atomically: true, encoding: .utf8)
		let config = try Factory.Instance.createConfig(path: rcUrl.path)

		for legacy in [
			"https://www.linphone.org/releases",
			"https://www.linphone.org/releases/",
			"https://download.linphone.org/releases",
			"https://download.linphone.org/releases/",
			"  http://DOWNLOAD.LINPHONE.ORG/Releases/  "
		] {
			config.setString(section: "misc", key: "version_check_url_root", value: legacy)
			XCTAssertTrue(CorePreferences.migrateLegacyUpdateCheckServerUrl(config: config), "Expected migration for \(legacy)")
			XCTAssertEqual(
				config.getString(section: "misc", key: "version_check_url_root", defaultString: ""),
				CorePreferences.anUpdateCheckServerUrl
			)
			// Idempotence: second call on the AN URL returns false
			XCTAssertFalse(CorePreferences.migrateLegacyUpdateCheckServerUrl(config: config))
		}
	}

	func testMigrateLegacyUpdateCheckServerUrlPreservesAbsentCustomAndNearMissUrls() throws {
		let dir = FileManager.default.temporaryDirectory
			.appendingPathComponent("an-update-url-keep-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: dir) }

		let rcUrl = dir.appendingPathComponent("linphonerc")
		try "".write(to: rcUrl, atomically: true, encoding: .utf8)
		let config = try Factory.Instance.createConfig(path: rcUrl.path)

		// Absent key stays untouched
		XCTAssertFalse(CorePreferences.migrateLegacyUpdateCheckServerUrl(config: config))
		XCTAssertEqual(config.hasEntry(section: "misc", key: "version_check_url_root"), 0)

		// Empty string removes the key in lpconfig; absent/empty stays untouched (disables update check)
		config.setString(section: "misc", key: "version_check_url_root", value: "")
		XCTAssertFalse(CorePreferences.migrateLegacyUpdateCheckServerUrl(config: config))
		XCTAssertEqual(config.hasEntry(section: "misc", key: "version_check_url_root"), 0)
		XCTAssertFalse(CorePreferences.isUpdateCheckEnabled(url: ""))
		XCTAssertFalse(CorePreferences.isUpdateCheckEnabled(url: "   "))
		XCTAssertTrue(CorePreferences.isUpdateCheckEnabled(url: CorePreferences.anUpdateCheckServerUrl))

		// Custom MDM/staging URLs and near-misses must not migrate
		for keep in [
			"https://staging.example.com/app/linphone",
			"https://download.linphone.org/releases/ios",
			"https://linphone.org.example.com/releases",
			"https://download.linphone.org/releases?v=1"
		] {
			config.setString(section: "misc", key: "version_check_url_root", value: keep)
			XCTAssertFalse(CorePreferences.migrateLegacyUpdateCheckServerUrl(config: config), "Must not migrate \(keep)")
			XCTAssertEqual(config.getString(section: "misc", key: "version_check_url_root", defaultString: ""), keep)
		}
	}

	// MARK: - Restored install: new instance id and no kept REGISTER Call-ID

	func testRestoredInstallDropsKeptRegisterCallIds() throws {
		let dir = FileManager.default.temporaryDirectory
			.appendingPathComponent("an-restore-callid-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: dir) }

		let rcUrl = dir.appendingPathComponent("linphonerc")
		try "".write(to: rcUrl, atomically: true, encoding: .utf8)
		let config = try Factory.Instance.createConfig(path: rcUrl.path)
		let section = CoreContext.registerCallIdSection
		let key = "sips_100@example.sip.callpipe.com"
		config.setString(section: "misc", key: "uuid", value: "11111111-2222-3333-4444-555555555555")
		config.setString(section: section, key: key, value: "AbCdEf0123")

		// First launch with this update only records the vendor id: same phone, the Call-ID stays
		CoreContext.renewInstanceIdAfterRestore(config: config, vendorId: "VENDOR-A")
		XCTAssertEqual(config.getString(section: section, key: key, defaultString: ""), "AbCdEf0123")
		XCTAssertEqual(config.getString(section: "misc", key: "uuid", defaultString: ""), "11111111-2222-3333-4444-555555555555")

		// Later launches on the same phone keep it too
		CoreContext.renewInstanceIdAfterRestore(config: config, vendorId: "VENDOR-A")
		XCTAssertEqual(config.getString(section: section, key: key, defaultString: ""), "AbCdEf0123")

		// Restored onto another phone: new instance id, and the old phone's Call-ID is gone
		CoreContext.renewInstanceIdAfterRestore(config: config, vendorId: "VENDOR-B")
		XCTAssertEqual(config.getString(section: section, key: key, defaultString: ""), "")
		XCTAssertNotEqual(config.getString(section: "misc", key: "uuid", defaultString: ""), "11111111-2222-3333-4444-555555555555")

		// Saved to the file, so the SDK reading it at the first REGISTER sees no Call-ID
		let reread = try Factory.Instance.createConfig(path: rcUrl.path)
		XCTAssertEqual(reread.getString(section: section, key: key, defaultString: ""), "")
		XCTAssertEqual(reread.getString(section: "app", key: "instance_uuid_vendor", defaultString: ""), "VENDOR-B")
	}

	// MARK: - #9: Deferred camera permission & QR scanner action mapping

	func testQRScannerCameraActionMapping() {
		XCTAssertEqual(QRScannerController.cameraAction(for: .authorized), .startSession)
		XCTAssertEqual(QRScannerController.cameraAction(for: .notDetermined), .requestPermission)
		XCTAssertEqual(QRScannerController.cameraAction(for: .denied), .showDenied)
		XCTAssertEqual(QRScannerController.cameraAction(for: .restricted), .showDenied)
	}

	func testOnboardingPermissionsCompletionIgnoresCameraStatus() {
		XCTAssertTrue(
			PermissionManager.allOnboardingPermissionsRequested(
				micDetermined: true,
				contactsNeeded: false,
				contactsDetermined: false,
				notificationsDetermined: true
			)
		)
		XCTAssertFalse(
			PermissionManager.allOnboardingPermissionsRequested(
				micDetermined: true,
				contactsNeeded: true,
				contactsDetermined: false,
				notificationsDetermined: true
			)
		)
		XCTAssertFalse(
			PermissionManager.allOnboardingPermissionsRequested(
				micDetermined: false,
				contactsNeeded: false,
				contactsDetermined: true,
				notificationsDetermined: true
			)
		)
	}
}
