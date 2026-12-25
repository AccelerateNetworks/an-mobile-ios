/*
 * Copyright (c) 2010-2023 Belledonne Communications SARL.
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

class MDMManagerTests: XCTestCase {

	private let managedKey = "com.apple.configuration.managed"
	private var suiteName: String!
	private var testDefaults: UserDefaults!
	private let dummyRootCa = """
	-----BEGIN CERTIFICATE-----
	MIIDdummyTESTCERTIFICATEVALUEForUnitTestsOnly1234567890abcdefABCDEF
	-----END CERTIFICATE-----
	"""

	override func setUp() {
		super.setUp()
		suiteName = "MDMManagerTests.\(UUID().uuidString)"
		testDefaults = UserDefaults(suiteName: suiteName)!
	}

	override func tearDown() {
		if let suiteName = suiteName {
			UserDefaults.standard.removePersistentDomain(forName: suiteName)
		}
		testDefaults = nil
		suiteName = nil
		super.tearDown()
	}

	func testApplyMdmConfigSetsRootCa() throws {
		let mdmConfig: [String: Any] = ["rootCa": dummyRootCa]
		testDefaults.set(mdmConfig, forKey: managedKey)

		let config = Config.newForSharedCore(
			appGroupId: Bundle.main.object(forInfoDictionaryKey: "APP_GROUP_NAME") as? String ?? "group.test",
			configFilename: "linphonerc-test",
			factoryConfigFilename: nil
		)

		let core = try Factory.Instance.createCoreWithConfig(config: config!, systemContext: nil)
		let manager = MDMManager(userDefaults: testDefaults)

		let appliedExpectation = expectation(forNotification: MDMManager.configurationAppliedNotification, object: manager) { notification in
			guard let config = notification.userInfo?["config"] as? [String: Any] else { return false }
			return (config["rootCa"] as? String) == self.dummyRootCa
		}

		manager.applyMdmConfigToCore(core: core)

		wait(for: [appliedExpectation], timeout: 5)

		XCTAssertEqual(core.rootCaData, dummyRootCa,
					   "core.rootCaData should equal the MDM-provided rootCa after applyMdmConfigToCore")
	}

}
