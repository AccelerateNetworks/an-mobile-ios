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

/// End-to-end call to the Accelerate Networks music-on-hold test line (*9664).
///
/// Registers a real extension on a private Core, dials *9664, waits for media, checks that
/// inbound RTP audio is flowing, then hangs up. It talks to the production PBX, so it is
/// skipped unless the test extension is given through the scheme/test plan environment:
///
///   AN_TEST_SIP_USERNAME, AN_TEST_SIP_PASSWORD, AN_TEST_SIP_DOMAIN, AN_TEST_SIP_PROXY (optional)
///
/// e.g. `TEST_RUNNER_AN_TEST_SIP_USERNAME=1001 ... xcodebuild test -scheme LinphoneAppTests
/// -only-testing:LinphoneAppTests/MusicTestLineCallTests` (xcodebuild forwards TEST_RUNNER_*).
///
/// The Core uses file-based audio and random ports, so it needs no microphone permission and
/// does not collide with the host app's own Core. It is driven by iterate() on the test thread.
final class MusicTestLineCallTests: XCTestCase {

	static let musicTestLine = "*9664"
	private let registerTimeout: TimeInterval = 20
	private let answerTimeout: TimeInterval = 30
	private let listenDuration: TimeInterval = 8
	private let endTimeout: TimeInterval = 10

	private var core: Core!
	private var account: Account!
	private var domain = ""

	override func setUpWithError() throws {
		let env = ProcessInfo.processInfo.environment
		let username = env["AN_TEST_SIP_USERNAME"] ?? ""
		let password = env["AN_TEST_SIP_PASSWORD"] ?? ""
		domain = env["AN_TEST_SIP_DOMAIN"] ?? ""
		let proxy = env["AN_TEST_SIP_PROXY"] ?? ""
		try XCTSkipIf(username.isEmpty || password.isEmpty || domain.isEmpty,
					  "No test extension credentials given, skipping the *9664 call test")

		let factory = Factory.Instance
		core = try factory.createCore(configPath: nil, factoryConfigPath: nil, systemContext: nil)
		core.autoIterateEnabled = false
		core.useFiles = true // no audio hardware or mic permission needed; we send silence
		core.videoCaptureEnabled = false
		core.videoDisplayEnabled = false
		if let transports = core.transports {
			transports.udpPort = -1
			transports.tcpPort = -1
			transports.tlsPort = -1
			try core.setTransports(newValue: transports)
		}
		try core.start()

		let authInfo = try factory.createAuthInfo(username: username, userid: nil, passwd: password,
												  ha1: nil, realm: nil, domain: domain)
		core.addAuthInfo(info: authInfo)

		let params = try core.createAccountParams()
		try params.setIdentityaddress(newValue: try factory.createAddress(addr: "sip:\(username)@\(domain)"))
		let server = try factory.createAddress(addr: proxy.isEmpty ? "sip:\(domain)" : proxy)
		if proxy.isEmpty {
			try server.setTransport(newValue: .Tls)
		}
		try params.setServeraddress(newValue: server)
		params.registerEnabled = true
		account = try core.createAccount(params: params)
		try core.addAccount(account: account)
		core.defaultAccount = account
	}

	override func tearDownWithError() throws {
		guard let core = core else { return }
		try? core.terminateAllCalls()
		_ = iterate(until: endTimeout) { core.callsNb == 0 }
		core.clearAccounts()
		core.clearAllAuthInfo()
		core.stop()
		self.core = nil
	}

	func testCallMusicTestLineAndReceiveAudio() throws {
		XCTAssertTrue(iterate(until: registerTimeout) { self.account.state == .Ok },
					  "Extension did not register, state is [\(account.state)]")

		// Same path as the dialer: a star code must reach the PBX untouched
		let address = try XCTUnwrap(core.interpretUrl(url: Self.musicTestLine, applyInternationalPrefix: false),
									"Could not interpret \(Self.musicTestLine)")
		XCTAssertEqual(address.username, Self.musicTestLine)
		XCTAssertEqual(address.domain, domain)

		let callParams = try core.createCallParams(call: nil)
		callParams.videoEnabled = false
		callParams.account = account
		let call = try XCTUnwrap(core.inviteAddressWithParams(addr: address, params: callParams),
								 "Core refused to start the call")

		let answered = iterate(until: answerTimeout) {
			[.StreamsRunning, .End, .Error].contains(call.state)
		} && call.state == .StreamsRunning
		XCTAssertTrue(answered, "Music line never answered, call state is [\(call.state)] reason [\(call.reason)]")
		guard answered else { return }

		_ = iterate(until: listenDuration) { false } // let the music play for a while

		let stats = try XCTUnwrap(call.getStats(type: .Audio), "No audio stats for the call")
		XCTAssertGreaterThan(stats.downloadBandwidth, 0,
							 "No inbound audio from the music line (download bandwidth \(stats.downloadBandwidth) kbit/s)")
		XCTAssertEqual(call.state, .StreamsRunning, "Call dropped while listening")

		try call.terminate()
		XCTAssertTrue(iterate(until: endTimeout) { call.state == .Released || call.state == .End },
					  "Call did not end cleanly, state is [\(call.state)]")
	}

	private func iterate(until timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
		let deadline = Date().addingTimeInterval(timeout)
		while Date() < deadline {
			core.iterate()
			if condition() { return true }
			Thread.sleep(forTimeInterval: 0.02)
		}
		return condition()
	}
}
