/*
 * Copyright (c) 2010-2026 Belledonne Communications SARL.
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

/// Cross-platform UI test U2: Do Not Disturb main-screen banner, Turn off button,
/// Settings sync, and persistence across app relaunches.
final class DoNotDisturbToggleUITests: XCTestCase {

	private var app: XCUIApplication!

	override func setUp() {
		super.setUp()
		continueAfterFailure = false
		app = XCUIApplication()
	}

	override func tearDown() {
		// Ensure shared test devices (e.g. ANtest) are never left with Do Not Disturb enabled.
		if let app = app {
			app.terminate()
			app.launchArguments = ["--uitest-reset-dnd"]
			app.launch()
			_ = app.wait(for: .runningForeground, timeout: 10)
			_ = app.buttons["main_side_menu_button"].waitForExistence(timeout: 10)
			app.terminate()
		}
		super.tearDown()
	}

	func testDoNotDisturbBannerTurnOffAndPersistence() {
		// 1. Start from a deterministic DND-off state.
		app.launchArguments = ["--uitest-reset-dnd"]
		app.launch()
		XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15), "App failed to launch")

		let banner = app.otherElements["dnd_banner"]
		let turnOffButton = app.buttons["dnd_banner_turn_off"]
		XCTAssertFalse(banner.waitForExistence(timeout: 3), "DND banner should be hidden when DND is off")

		// 2. Open Settings -> Calls -> enable Do Not Disturb via explicit accessibility ID.
		openDoNotDisturbToggleInSettings()
		let dndToggle = app.switches["settings_calls_dnd_toggle"]
		XCTAssertTrue(dndToggle.waitForExistence(timeout: 10), "DND toggle not found by accessibility ID")
		XCTAssertEqual(dndToggle.value as? String, "0", "DND toggle should start off")

		tapSwitch(dndToggle)
		XCTAssertEqual(dndToggle.value as? String, "1", "DND toggle should be on after tap")

		// 3. Return to the main screen and verify the DND banner + Turn off button appear.
		let backButton = app.images["settings_back_button"]
		let backElement = backButton.exists ? backButton : app.otherElements["settings_back_button"]
		XCTAssertTrue(backElement.waitForExistence(timeout: 5), "Settings back button not found")
		backElement.tap()

		XCTAssertTrue(banner.waitForExistence(timeout: 10), "DND banner did not appear on main screen")
		XCTAssertTrue(turnOffButton.waitForExistence(timeout: 5), "Turn off button missing from DND banner")

		// 4. Relaunch without reset flag and confirm DND persisted ON.
		app.terminate()
		app.launchArguments = []
		app.launch()
		XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15), "App failed to relaunch")
		XCTAssertTrue(banner.waitForExistence(timeout: 10), "DND banner should persist across relaunch")
		XCTAssertTrue(turnOffButton.waitForExistence(timeout: 5), "Turn off button should persist across relaunch")

		// 5. Tap Turn off directly from the banner and verify immediate dismissal.
		turnOffButton.tap()
		XCTAssertTrue(waitForNonExistence(banner, timeout: 5), "DND banner did not disappear after tapping Turn off")

		// 6. Verify Settings reflects DND off.
		openDoNotDisturbToggleInSettings()
		XCTAssertTrue(dndToggle.waitForExistence(timeout: 10), "DND toggle not found on revisit")
		XCTAssertEqual(dndToggle.value as? String, "0", "Settings DND toggle should reflect Turn off from banner")

		// 7. Relaunch without reset flag and confirm DND persisted OFF.
		app.terminate()
		app.launchArguments = []
		app.launch()
		XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15), "App failed to relaunch after turning DND off")
		XCTAssertFalse(banner.waitForExistence(timeout: 3), "DND banner should stay hidden after relaunch")
	}

	private func openDoNotDisturbToggleInSettings() {
		let menuButton = app.buttons["main_side_menu_button"]
		XCTAssertTrue(menuButton.waitForExistence(timeout: 20), "Side menu button not found")
		menuButton.tap()

		let settingsEntry = app.otherElements["side_menu_settings_entry"]
		let settingsTarget = settingsEntry.waitForExistence(timeout: 5)
			? settingsEntry
			: app.staticTexts["side_menu_settings_entry"]
		XCTAssertTrue(settingsTarget.waitForExistence(timeout: 5), "Settings side-menu entry not found")
		settingsTarget.tap()

		let callsHeader = app.otherElements["settings_calls_section"]
		let callsTarget = callsHeader.waitForExistence(timeout: 5)
			? callsHeader
			: app.staticTexts["settings_calls_section"]
		XCTAssertTrue(callsTarget.waitForExistence(timeout: 5), "Calls section header not found")
		callsTarget.tap()
	}

	private func tapSwitch(_ toggle: XCUIElement) {
		if toggle.isHittable {
			toggle.tap()
		} else {
			toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
		}
	}

	private func waitForNonExistence(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
		let predicate = NSPredicate(format: "exists == false")
		let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
		return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
	}
}
