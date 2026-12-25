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

	func testClearLegacyBelledonneServerDefaultsClearsUpstreamAndPreservesCustom() {
		// Exact Belledonne defaults are detected (#8)
		XCTAssertTrue(CorePreferences.isLegacyBelledonneRlsUri("sips:rls@sip.linphone.org"))
		XCTAssertTrue(CorePreferences.isLegacyBelledonneRlsUri("  SIP:rls@SIP.LINPHONE.ORG:5060;transport=tls "))
		XCTAssertTrue(CorePreferences.isLegacyBelledonneRlsUri("sips:sip.linphone.org"))
		XCTAssertTrue(CorePreferences.isLegacyBelledonneRlsUri("\"RLS\" <sips:rls@sip.linphone.org;transport=tls>"))
		XCTAssertFalse(CorePreferences.isLegacyBelledonneRlsUri("sips:sip.linphone.org@acceleratenetworks.sip.callpipe.com"))
		XCTAssertFalse(CorePreferences.isLegacyBelledonneRlsUri("sips:rls@acceleratenetworks.sip.callpipe.com"))
		XCTAssertFalse(CorePreferences.isLegacyBelledonneRlsUri("sips:rls@sip.linphone.org.example.com"))
		XCTAssertFalse(CorePreferences.isLegacyBelledonneRlsUri(""))

		XCTAssertTrue(CorePreferences.isLegacyBelledonneAccountCreatorUrl("https://subscribe.linphone.org/api/"))
		XCTAssertTrue(CorePreferences.isLegacyBelledonneAccountCreatorUrl("http://SUBSCRIBE.LINPHONE.ORG"))
		XCTAssertFalse(CorePreferences.isLegacyBelledonneAccountCreatorUrl("https://provisioning.callpipe.com/api/"))
		XCTAssertFalse(CorePreferences.isLegacyBelledonneAccountCreatorUrl("https://subscribe.linphone.org.example.com/api/"))

		XCTAssertTrue(CorePreferences.isLegacyBelledonneContactsFilter("sip.linphone.org"))
		XCTAssertTrue(CorePreferences.isLegacyBelledonneContactsFilter("  SIP.LINPHONE.ORG "))
		XCTAssertFalse(CorePreferences.isLegacyBelledonneContactsFilter("acceleratenetworks.sip.callpipe.com"))
		XCTAssertFalse(CorePreferences.isLegacyBelledonneContactsFilter(""))

		// Config mutation clears only legacy Belledonne values and leaves custom values intact
		let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
		try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: dir) }
		let cfgPath = dir.appendingPathComponent("belledonne.rc").path

		guard let config = try? Factory.Instance.createConfig(path: cfgPath) else {
			XCTFail("Failed to create temp config")
			return
		}
		config.setString(section: "sip", key: "rls_uri", value: "sips:rls@sip.linphone.org")
		config.setString(section: "account_creator", key: "url", value: "https://subscribe.linphone.org/api/")
		config.setString(section: "ui", key: "contacts_filter", value: "sip.linphone.org")

		XCTAssertTrue(CorePreferences.clearLegacyBelledonneServerDefaults(config: config))
		// Empty string removes the key in lpconfig, so assert hasEntry == 0 (#8 Fable MF-1)
		XCTAssertEqual(config.hasEntry(section: "sip", key: "rls_uri"), 0)
		XCTAssertEqual(config.hasEntry(section: "account_creator", key: "url"), 0)
		XCTAssertEqual(config.hasEntry(section: "ui", key: "contacts_filter"), 0)
		XCTAssertFalse(CorePreferences.clearLegacyBelledonneServerDefaults(config: config))

		config.setString(section: "sip", key: "rls_uri", value: "sips:rls@an.callpipe.com")
		config.setString(section: "account_creator", key: "url", value: "https://an.callpipe.com/api/")
		config.setString(section: "ui", key: "contacts_filter", value: "an.callpipe.com")
		XCTAssertFalse(CorePreferences.clearLegacyBelledonneServerDefaults(config: config))
		XCTAssertEqual(config.getString(section: "sip", key: "rls_uri", defaultString: ""), "sips:rls@an.callpipe.com")
		XCTAssertEqual(config.getString(section: "account_creator", key: "url", defaultString: ""), "https://an.callpipe.com/api/")
		XCTAssertEqual(config.getString(section: "ui", key: "contacts_filter", defaultString: ""), "an.callpipe.com")
	}
}
