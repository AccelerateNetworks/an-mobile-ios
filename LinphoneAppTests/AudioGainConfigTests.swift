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

/// Unit tests for user-adjustable call audio gain bounds, formatting, and persistence (#38).
/// Mirrors `AudioGainConfigTest.kt` on Android.
final class AudioGainConfigTests: XCTestCase {
	func testDefaultsAndBoundsAreConsistent() {
		XCTAssertEqual(AudioGainConfig.defaultMicGainDb, 6)
		XCTAssertEqual(AudioGainConfig.defaultSpeakerGainDb, 0)
		XCTAssertEqual(AudioGainConfig.minGainDb, -12)
		XCTAssertEqual(AudioGainConfig.maxGainDb, 12)
	}

	func testSeedDefaultMicGainOnceAndPreserveUserOverrideAcrossColdStart() throws {
		let tempDir = FileManager.default.temporaryDirectory
			.appendingPathComponent("an-audio-gain-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: tempDir) }

		let rcUrl = tempDir.appendingPathComponent("linphonerc")
		let factoryUrl = tempDir.appendingPathComponent("linphonerc-factory")

		// Factory rc sets jitter_buffer_max_size=120 but intentionally omits mic_gain_db
		// so user slider adjustments survive cold starts.
		try """
		[rtp]
		jitter_buffer_max_size=120
		[sound]
		disable_ringing=0
		""".write(to: factoryUrl, atomically: true, encoding: .utf8)

		// Existing install user rc has no [sound] mic_gain_db entry yet
		try """
		[sip]
		sip_port=-1
		sip_tcp_port=-1
		sip_tls_port=-1
		keepalive_period=30000
		[rtp]
		jitter_buffer_max_size=500
		""".write(to: rcUrl, atomically: true, encoding: .utf8)

		// First launch (upgrade): seeds +6 dB once and enforces 120 ms jitter cap from factory
		let config1 = try Factory.Instance.createConfigWithFactory(path: rcUrl.path, factoryPath: factoryUrl.path)
		let core1 = try Factory.Instance.createCoreWithConfig(config: config1, systemContext: nil)
		try core1.start()
		defer {
			if core1.globalState == .On {
				core1.stop()
			}
		}
		XCTAssertEqual(config1.getInt(section: "rtp", key: "jitter_buffer_max_size", defaultValue: 0), 120)
		XCTAssertTrue(AudioGainConfig.seedDefaultMicGainIfUnset(core: core1))
		XCTAssertEqual(core1.micGainDb, 6)

		// User drags microphone gain slider to -3 dB and speaker gain to +4 dB
		// (liblinphone only writes to lpconfig when Core is in GlobalOn/GlobalConfiguring)
		core1.micGainDb = -3
		core1.playbackGainDb = 4
		try config1.sync()
		core1.stop()

		// Simulated cold start: brand-new Config + Core from the same files
		let config2 = try Factory.Instance.createConfigWithFactory(path: rcUrl.path, factoryPath: factoryUrl.path)
		let core2 = try Factory.Instance.createCoreWithConfig(config: config2, systemContext: nil)
		try core2.start()
		defer {
			if core2.globalState == .On {
				core2.stop()
			}
		}
		XCTAssertFalse(AudioGainConfig.seedDefaultMicGainIfUnset(core: core2))
		XCTAssertEqual(core2.micGainDb, -3)
		XCTAssertEqual(core2.playbackGainDb, 4)
		XCTAssertEqual(config2.getInt(section: "rtp", key: "jitter_buffer_max_size", defaultValue: 0), 120)
		core2.stop()
	}

	func testClampGainDbRoundsAndBoundsIncludingNonFiniteValues() {
		XCTAssertEqual(AudioGainConfig.clampGainDb(-99), -12)
		XCTAssertEqual(AudioGainConfig.clampGainDb(42), 12)
		XCTAssertEqual(AudioGainConfig.clampGainDb(5.6), 6)
		XCTAssertEqual(AudioGainConfig.clampGainDb(-3.2), -3)
		XCTAssertEqual(AudioGainConfig.clampGainDb(.nan), 0)
		XCTAssertEqual(AudioGainConfig.clampGainDb(.infinity), 0)
		XCTAssertEqual(AudioGainConfig.clampGainDb(-.infinity), 0)
	}

	func testFormatGainDbFormatsPositiveZeroAndNegativeValues() {
		XCTAssertEqual(AudioGainConfig.formatGainDb(6), "+6 dB")
		XCTAssertEqual(AudioGainConfig.formatGainDb(25), "+12 dB")
		XCTAssertEqual(AudioGainConfig.formatGainDb(0), "0 dB")
		XCTAssertEqual(AudioGainConfig.formatGainDb(-0.0), "0 dB")
		XCTAssertEqual(AudioGainConfig.formatGainDb(-6), "-6 dB")
		XCTAssertEqual(AudioGainConfig.formatGainDb(-50), "-12 dB")
	}
}
