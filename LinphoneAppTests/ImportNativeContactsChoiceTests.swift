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
import linphonesw
@testable import LinphoneApp

final class ImportNativeContactsChoiceTests: XCTestCase {
	
	private func makePreferences() throws -> (CorePreferences, Config) {
		// A fresh file each time, so values from an earlier run don't leak in.
		let config = try XCTUnwrap(Config.newForSharedCore(
			appGroupId: Bundle.main.object(forInfoDictionaryKey: "APP_GROUP_NAME") as? String ?? "group.test",
			configFilename: "linphonerc-contacts-test-\(UUID().uuidString)",
			factoryConfigFilename: nil
		))
		return (CorePreferences(config: config), config)
	}
	
	func testChoiceIsOfferedByDefault() throws {
		let (preferences, _) = try makePreferences()
		XCTAssertTrue(preferences.importNativeContacts)
		XCTAssertFalse(preferences.importNativeContactsChosenByUser)
		XCTAssertTrue(preferences.showImportNativeContactsChoice)
	}
	
	func testChoiceIsHiddenWhenProvisioningTurnsImportOff() throws {
		let (_, config) = try makePreferences()
		config.setBool(section: "app", key: "import_native_contacts", value: false)
		let preferences = CorePreferences(config: config)
		XCTAssertFalse(preferences.showImportNativeContactsChoice)
	}
	
	func testUserNoKeepsTheChoiceVisible() throws {
		let (preferences, config) = try makePreferences()
		preferences.chooseImportNativeContacts(false)
		XCTAssertFalse(preferences.importNativeContacts)
		XCTAssertTrue(preferences.importNativeContactsChosenByUser)
		XCTAssertTrue(preferences.showImportNativeContactsChoice)
		XCTAssertFalse(config.getBool(section: "app", key: "import_native_contacts", defaultValue: true))
		XCTAssertTrue(config.getBool(section: "app", key: "import_native_contacts_chosen_by_user", defaultValue: false))
	}
	
	func testUserImportTurnsImportOn() throws {
		let (preferences, _) = try makePreferences()
		preferences.chooseImportNativeContacts(false)
		preferences.chooseImportNativeContacts(true)
		XCTAssertTrue(preferences.importNativeContacts)
		XCTAssertTrue(preferences.showImportNativeContactsChoice)
	}
}
