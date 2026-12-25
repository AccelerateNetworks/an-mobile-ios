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

/// Regression tests for the last-URL-wins pending deep-link deferral contract (#51).
final class PendingURLSlotTests: XCTestCase {
	func testStoreAndTakeReplaysSingleURLOnce() {
		var slot = PendingURLSlot()
		let first = URL(string: "tel:+12065550100")!

		XCTAssertNil(slot.pending)
		XCTAssertNil(slot.store(first))
		XCTAssertEqual(slot.pending, first)

		XCTAssertEqual(slot.take(), first)
		XCTAssertNil(slot.pending)
		XCTAssertNil(slot.take())
	}

	func testSecondURLOverwritesFirstAndReportsReplacedURL() {
		var slot = PendingURLSlot()
		let first = URL(string: "tel:+12065550100")!
		let second = URL(string: "linphone-config://example.com/cfg.xml")!

		XCTAssertNil(slot.store(first))
		let replaced = slot.store(second)
		XCTAssertEqual(replaced, first)
		XCTAssertEqual(slot.take(), second)
		XCTAssertNil(slot.take())
	}
}
