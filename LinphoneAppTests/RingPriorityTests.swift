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

/// Shared vectors (ring_priority_vectors.json, the same file as the Android and desktop tests) and the API client.
final class RingPriorityTests: XCTestCase {
	private static let token = String(repeating: "ab", count: 32)
	private static let url = "https://pbx.example/app/an_ring_priority/api.php"

	private func vectors() throws -> [String: Any] {
		let file = try XCTUnwrap(Bundle(for: RingPriorityTests.self).url(forResource: "ring_priority_vectors", withExtension: "json"))
		return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
	}

	func testListAndExplanationVectors() throws {
		let cases = try XCTUnwrap(vectors()["cases"] as? [[String: Any]])
		XCTAssertEqual(cases.count, 13)
		for item in cases {
			let name = item["name"] as? String ?? "?"
			let state = try XCTUnwrap(RingPriorityState.parse(item), name)
			let expected = (item["rows"] as? [[String: String]] ?? []).map {
				RingPriorityRow(label: $0["label"] ?? "", value: $0["value"] ?? "", secondary: $0["secondary"] ?? "", section: $0["section"] ?? "")
			}
			XCTAssertEqual(RingPriorityRules.rows(ringFirst: state.ringFirst, devices: state.devices), expected, name)
			XCTAssertEqual(RingPriorityRules.explanation(ringFirst: state.ringFirst, othersAfter: state.othersAfter, devices: state.devices),
						   item["explanation"] as? String, name)
			XCTAssertEqual(RingPriorityRules.moreExpanded(ringFirst: state.ringFirst), item["more_expanded"] as? Bool, name)
			XCTAssertEqual(RingPriorityRules.delayEnabled(ringFirst: state.ringFirst), item["delay_enabled"] as? Bool, name)
		}
	}

	func testAllowlistAndNameVectors() throws {
		let api = try XCTUnwrap(vectors()["api"] as? [String: Any])
		for value in api["ring_first_valid"] as? [String] ?? [] {
			XCTAssertTrue(RingPriorityRules.isValidRingFirst(value), value)
		}
		for value in api["ring_first_invalid"] as? [String] ?? [] {
			XCTAssertFalse(RingPriorityRules.isValidRingFirst(value), value)
		}
		let valid = try XCTUnwrap(api["others_after_valid"] as? [Any])
		XCTAssertEqual(valid.count, 5)
		for value in valid {
			XCTAssertNotNil(RingPriorityOthersAfter.from(json: value), "\(value)")
		}
		let invalid = try XCTUnwrap(api["others_after_invalid"] as? [Any])
		XCTAssertEqual(invalid.count, 7)
		for value in invalid {
			XCTAssertNil(RingPriorityOthersAfter.from(json: value), "\(value)")
		}
		XCTAssertNil(RingPriorityOthersAfter.from(json: true))
		for pair in api["name_url"] as? [[String]] ?? [] {
			XCTAssertEqual(RingPriorityRules.nameUrl(pair[0]), pair[1])
		}
		for pair in api["names"] as? [[String]] ?? [] {
			XCTAssertEqual(RingPriorityRules.normalizeName(pair[0]), pair[1])
		}
	}

	func testConfigNeedsHttpsAndAHexToken() {
		XCTAssertNotNil(RingPriorityConfig.from(url: RingPriorityTests.url, token: RingPriorityTests.token))
		XCTAssertNil(RingPriorityConfig.from(url: "", token: ""))
		XCTAssertNil(RingPriorityConfig.from(url: RingPriorityTests.url, token: ""))
		XCTAssertNil(RingPriorityConfig.from(url: RingPriorityTests.url, token: "xyz"))
		XCTAssertNil(RingPriorityConfig.from(url: "http://pbx.example/api.php", token: RingPriorityTests.token))
		XCTAssertNil(RingPriorityConfig.from(url: "ftp://pbx.example/api.php", token: RingPriorityTests.token))
#if DEBUG
		XCTAssertNotNil(RingPriorityConfig.from(url: "http://127.0.0.1:18091/app/an_ring_priority/api.php", token: RingPriorityTests.token))
#endif
	}

	func testDeviceNames() {
		XCTAssertEqual(RingPriorityDeviceName.name(forMachine: "iPhone17,3"), "iPhone 16")
		XCTAssertEqual(RingPriorityDeviceName.name(forMachine: "iPad16,3"), "iPad Pro")
		XCTAssertEqual(RingPriorityDeviceName.name(forMachine: "iPhone99,9"), "iPhone")
		XCTAssertEqual(RingPriorityDeviceName.name(forMachine: "iPad99,9"), "iPad")
		XCTAssertFalse(RingPriorityDeviceName.current.isEmpty)
		XCTAssertLessThanOrEqual(RingPriorityDeviceName.current.count, 40)
	}

	func testSaveErrorTexts() {
		XCTAssertEqual(RingPriorityError.network.saveText, "Couldn't save. Check your connection and try again.")
		XCTAssertEqual(RingPriorityError.http(400).saveText, "The server didn't accept this choice.")
		XCTAssertEqual(RingPriorityError.http(403).saveText, "This device isn't allowed to change this setting.")
		XCTAssertEqual(RingPriorityError.http(409).saveText, "Your administrator set up ringing for this extension, so it can't be changed here.")
		XCTAssertEqual(RingPriorityError.http(429).saveText, "Too many changes. Try again in a minute.")
		XCTAssertEqual(RingPriorityError.http(500).saveText, "Couldn't save (error 500). Try again later.")
		XCTAssertEqual(RingPriorityError.badAnswer.saveText, "Couldn't save: unexpected answer from the server.")
	}

	// MARK: - API client against a stubbed URL loading system

	private static let answer = """
	{"ring_first": "device:22222222-2222-4222-8222-222222222222", "others_after": 10, "active": true, "devices": [
	 {"id": "11111111-1111-4111-8111-111111111111", "class": "phone", "name": "", "this_device": true, "online": true},
	 {"id": "22222222-2222-4222-8222-222222222222", "class": "computer", "name": "Sam's MacBook", "this_device": false, "online": true}]}
	"""

	override func tearDown() {
		RingPriorityStub.handler = nil
		RingPriorityStub.requests = []
		RingPriorityStub.bodies = []
		super.tearDown()
	}

	private func api(url: String = RingPriorityTests.url) -> RingPriorityApi {
		let config = RingPriorityConfig.from(url: url, token: RingPriorityTests.token)!
		return RingPriorityApi(config: config, session: RingPriorityApi.makeSession(protocolClasses: [RingPriorityStub.self]))
	}

	private func stub(_ status: Int, _ body: String) {
		RingPriorityStub.handler = { request in
			(HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!, Data(body.utf8), nil)
		}
	}

	private func getResult(_ api: RingPriorityApi) -> Result<RingPriorityState, RingPriorityError>? {
		let done = expectation(description: "get")
		var result: Result<RingPriorityState, RingPriorityError>?
		api.get { result = $0; done.fulfill() }
		wait(for: [done], timeout: 10)
		return result
	}

	private func putResult(_ api: RingPriorityApi, _ ringFirst: String, _ othersAfter: RingPriorityOthersAfter) -> Result<RingPriorityState, RingPriorityError>? {
		let done = expectation(description: "put")
		var result: Result<RingPriorityState, RingPriorityError>?
		api.put(ringFirst: ringFirst, othersAfter: othersAfter) { result = $0; done.fulfill() }
		wait(for: [done], timeout: 10)
		return result
	}

	func testGetParsesTheAnswerAndSendsTheTokenOnlyInTheHeader() throws {
		stub(200, RingPriorityTests.answer)
		let state = try XCTUnwrap(try getResult(api())?.get())
		XCTAssertEqual(state.ringFirst, "device:22222222-2222-4222-8222-222222222222")
		XCTAssertEqual(state.othersAfter, .seconds(10))
		XCTAssertEqual(state.devices.count, 2)
		XCTAssertTrue(state.devices[0].thisDevice)
		let req = try XCTUnwrap(RingPriorityStub.requests.first)
		XCTAssertEqual(req.httpMethod, "GET")
		XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer " + RingPriorityTests.token)
		XCTAssertEqual(req.value(forHTTPHeaderField: "Accept"), "application/json")
		XCTAssertFalse(req.url!.absoluteString.contains(RingPriorityTests.token))
	}

	func testPutSendsJsonAndReturnsTheServerAnswer() throws {
		stub(200, RingPriorityTests.answer)
		let state = try XCTUnwrap(try putResult(api(), "device:22222222-2222-4222-8222-222222222222", .seconds(10))?.get())
		XCTAssertEqual(state.othersAfter, .seconds(10))
		let req = try XCTUnwrap(RingPriorityStub.requests.first)
		XCTAssertEqual(req.httpMethod, "PUT")
		XCTAssertEqual(req.value(forHTTPHeaderField: "Content-Type"), "application/json")
		let body = try XCTUnwrap(JSONSerialization.jsonObject(with: RingPriorityStub.bodies.first ?? Data()) as? [String: Any])
		XCTAssertEqual(body["ring_first"] as? String, "device:22222222-2222-4222-8222-222222222222")
		XCTAssertEqual(body["others_after"] as? Int, 10)
		XCTAssertEqual(body.count, 2)

		stub(200, RingPriorityTests.answer.replacingOccurrences(of: "\"others_after\": 10", with: "\"others_after\": \"never\""))
		RingPriorityStub.bodies = []
		_ = putResult(api(), "phone", .never)
		let body2 = try XCTUnwrap(JSONSerialization.jsonObject(with: RingPriorityStub.bodies.first ?? Data()) as? [String: Any])
		XCTAssertEqual(body2["others_after"] as? String, "never")
		XCTAssertEqual(body2["ring_first"] as? String, "phone")
	}

	func testHttpErrorsAreReported() {
		for code in [400, 401, 403, 409, 429, 500, 503] {
			stub(code, "{\"error\": \"x\"}")
			guard case .failure(let err)? = putResult(api(), "all", .seconds(5)) else { XCTFail("\(code)"); continue }
			XCTAssertEqual(err, .http(code))
			guard case .failure(let getErr)? = getResult(api()) else { XCTFail("\(code)"); continue }
			XCTAssertEqual(getErr, .http(code))
		}
	}

	func testNetworkFailureAndTimeout() {
		for failure in [URLError(.timedOut), URLError(.notConnectedToInternet)] {
			RingPriorityStub.handler = { _ in (nil, nil, failure) }
			guard case .failure(let err)? = getResult(api()) else { XCTFail("\(failure)"); continue }
			XCTAssertEqual(err, .network)
		}
	}

	func testBadAnswersAreRefused() {
		let bad = [
			"{not json",
			"[]",
			RingPriorityTests.answer.replacingOccurrences(of: "\"others_after\": 10", with: "\"others_after\": 30"),
			RingPriorityTests.answer.replacingOccurrences(of: "\"others_after\": 10", with: "\"others_after\": \"5\""),
			RingPriorityTests.answer.replacingOccurrences(of: "device:2222", with: "laptop:2222"),
			"{\"others_after\": 5, \"devices\": []}"
		]
		for body in bad {
			stub(200, body)
			guard case .failure(let err)? = getResult(api()) else { XCTFail(body); continue }
			XCTAssertEqual(err, .badAnswer, body)
		}
	}

	func testInvalidValuesAreNotSent() {
		RingPriorityStub.handler = { _ in XCTFail("no request expected"); return (nil, nil, URLError(.badURL)) }
		guard case .failure(let err)? = putResult(api(), "laptop", .seconds(5)) else { XCTFail(); return }
		XCTAssertEqual(err, .invalidValue)
		XCTAssertTrue(RingPriorityStub.requests.isEmpty)
	}

	func testNameGoesToActionNameInTheQuery() throws {
		stub(204, "")
		let done = expectation(description: "name")
		var ok = false
		api(url: RingPriorityTests.url + "?d=1").putName(id: "11111111-1111-4111-8111-111111111111", name: "  iPhone   16  ") { result in
			if case .success = result { ok = true }
			done.fulfill()
		}
		wait(for: [done], timeout: 10)
		XCTAssertTrue(ok)
		let req = try XCTUnwrap(RingPriorityStub.requests.first)
		XCTAssertEqual(req.url?.absoluteString, "https://pbx.example/app/an_ring_priority/api.php?d=1&action=name")
		XCTAssertEqual(req.httpMethod, "PUT")
		let body = try XCTUnwrap(JSONSerialization.jsonObject(with: RingPriorityStub.bodies.first ?? Data()) as? [String: String])
		XCTAssertEqual(body, ["id": "11111111-1111-4111-8111-111111111111", "name": "iPhone 16"])
	}

	func testNameMarkerChangesWithIdNameOrUrl() {
		let base = RingPriorityService.nameMarker(id: "a", name: "iPhone", url: "u")
		XCTAssertEqual(base, RingPriorityService.nameMarker(id: "a", name: "iPhone", url: "u"))
		XCTAssertNotEqual(base, RingPriorityService.nameMarker(id: "b", name: "iPhone", url: "u"))
		XCTAssertNotEqual(base, RingPriorityService.nameMarker(id: "a", name: "iPad", url: "u"))
		XCTAssertNotEqual(base, RingPriorityService.nameMarker(id: "a", name: "iPhone", url: "v"))
	}
}

final class RingPriorityStub: URLProtocol {
	static var handler: ((URLRequest) -> (HTTPURLResponse?, Data?, Error?))?
	static var requests: [URLRequest] = []
	static var bodies: [Data] = []

	override class func canInit(with request: URLRequest) -> Bool { true }
	override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

	override func startLoading() {
		RingPriorityStub.requests.append(request)
		if let stream = request.httpBodyStream {
			stream.open()
			var data = Data()
			var buf = [UInt8](repeating: 0, count: 4096)
			while stream.hasBytesAvailable {
				let count = stream.read(&buf, maxLength: buf.count)
				if count <= 0 { break }
				data.append(buf, count: count)
			}
			stream.close()
			RingPriorityStub.bodies.append(data)
		} else if let body = request.httpBody {
			RingPriorityStub.bodies.append(body)
		}
		guard let handler = RingPriorityStub.handler else {
			client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return
		}
		let (response, data, error) = handler(request)
		if let error {
			client?.urlProtocol(self, didFailWithError: error); return
		}
		if let response { client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed) }
		if let data, !data.isEmpty { client?.urlProtocol(self, didLoad: data) }
		client?.urlProtocolDidFinishLoading(self)
	}

	override func stopLoading() {}
}
