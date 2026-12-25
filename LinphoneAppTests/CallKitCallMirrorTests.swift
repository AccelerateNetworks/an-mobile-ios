import XCTest
@testable import LinphoneApp

final class CallKitCallMirrorTests: XCTestCase {

	func testIncomingTrackLookupAndForgetByUuidAndCallId() {
		let mirror = CallKitCallMirror()
		let uuid = UUID()

		let displaced = mirror.track(uuid: uuid, info: CallInfo.newIncomingCallInfo(callId: "cid-1"))
		XCTAssertNil(displaced)
		XCTAssertEqual(mirror.uuid(forCallId: "cid-1"), uuid)
		XCTAssertEqual(mirror.callId(for: uuid), "cid-1")
		XCTAssertEqual(mirror.info(for: uuid)?.callId, "cid-1")
		XCTAssertEqual(mirror.info(for: uuid)?.isOutgoing, false)

		// Forgetting by UUID clears both maps so a late CXAnswerCallAction sees nil (#44).
		let removed = mirror.forget(uuid: uuid)
		XCTAssertEqual(removed?.callId, "cid-1")
		XCTAssertNil(mirror.info(for: uuid))
		XCTAssertNil(mirror.callId(for: uuid))
		XCTAssertNil(mirror.uuid(forCallId: "cid-1"))
		XCTAssertNil(mirror.forget(uuid: uuid))

		// Forgetting by callId also clears both maps.
		let uuid2 = UUID()
		mirror.track(uuid: uuid2, info: CallInfo.newIncomingCallInfo(callId: "cid-2"))
		let removedByCallId = mirror.forget(callId: "cid-2")
		XCTAssertEqual(removedByCallId?.uuid, uuid2)
		XCTAssertEqual(removedByCallId?.info?.callId, "cid-2")
		XCTAssertNil(mirror.info(for: uuid2))
		XCTAssertNil(mirror.uuid(forCallId: "cid-2"))
		XCTAssertNil(mirror.forget(callId: ""))
	}

	func testIncomingEntryWithEmptyCallIdIsNotPutInPendingOutgoingPools() {
		let mirror = CallKitCallMirror()
		let incomingEmptyUuid = UUID()
		mirror.track(uuid: incomingEmptyUuid, info: CallInfo.newIncomingCallInfo(callId: ""))

		XCTAssertNotNil(mirror.info(for: incomingEmptyUuid))
		XCTAssertNil(mirror.pendingUnboundUuid())
		// An autonomous outgoing REFER call must not hijack an incoming empty-callId entry.
		XCTAssertEqual(mirror.resolveOutgoing(callId: "cid-ref", preferredUuid: nil), .untracked)
	}

	func testInfoSnapshotIsValueIsolatedFromLaterRekey() {
		let mirror = CallKitCallMirror()
		let uuid = UUID()
		mirror.track(uuid: uuid, info: CallInfo.newIncomingCallInfo(callId: "cid-initial"))

		// Snapshot taken before rekey must not observe mutations made under lock afterward (#44).
		let snapshotBefore = mirror.info(for: uuid)
		XCTAssertEqual(snapshotBefore?.callId, "cid-initial")

		let rekeyResult = mirror.rekey(uuid: uuid, to: "cid-referred")
		XCTAssertTrue(rekeyResult.updated)
		XCTAssertNil(rekeyResult.displaced)

		XCTAssertEqual(snapshotBefore?.callId, "cid-initial")
		XCTAssertEqual(mirror.callId(for: uuid), "cid-referred")
		XCTAssertNil(mirror.uuid(forCallId: "cid-initial"))
		XCTAssertEqual(mirror.uuid(forCallId: "cid-referred"), uuid)
	}

	func testAlreadyBoundCallDoesNotStealAnotherCallsPendingUuid() {
		// Regression for Fable batch 14 MF-2(a): call A is bound, user dials call B (pending),
		// then call A receives a later OutgoingRinging/EarlyMedia event. Call A must NOT steal B's UUID.
		let mirror = CallKitCallMirror()
		let uuidA = UUID()
		let uuidB = UUID()

		mirror.track(uuid: uuidA, info: CallInfo.newOutgoingCallInfo(addr: nil, isSas: false, displayName: "Alice", isVideo: false, isConference: false))
		XCTAssertEqual(mirror.resolveOutgoing(callId: "cid-A", preferredUuid: uuidA), .startedConnecting(uuidA, displaced: nil))

		// User starts call B while call A is still ringing.
		mirror.track(uuid: uuidB, info: CallInfo.newOutgoingCallInfo(addr: nil, isSas: false, displayName: "Bob", isVideo: false, isConference: false))

		// Call A receives 180/183 -> must return .alreadyBound(uuidA) and leave uuidB untouched.
		XCTAssertEqual(mirror.resolveOutgoing(callId: "cid-A", preferredUuid: uuidA), .alreadyBound(uuidA))
		XCTAssertEqual(mirror.uuid(forCallId: "cid-A"), uuidA)
		XCTAssertNotNil(mirror.info(for: uuidA))
		XCTAssertNotNil(mirror.info(for: uuidB))
		XCTAssertEqual(mirror.callId(for: uuidB), "")

		// Call B later resolves to its own call-id cleanly.
		XCTAssertEqual(mirror.resolveOutgoing(callId: "cid-B", preferredUuid: uuidB), .startedConnecting(uuidB, displaced: nil))
		XCTAssertEqual(mirror.uuid(forCallId: "cid-B"), uuidB)
		XCTAssertEqual(mirror.uuid(forCallId: "cid-A"), uuidA)
	}

	func testStalePendingDialAndStaleReferNeverPoisonNextDialedCall() {
		// Regression for Fable batch 14 MF-2(b): a stale pending dialed UUID or a stale REFER-rekeyed UUID
		// must never be stolen by a subsequent user-dialed call carrying its own explicit preferredUuid.
		let mirror = CallKitCallMirror()
		let staleDialUuid = UUID()
		let staleReferUuid = UUID()
		let realDialUuid = UUID()

		mirror.track(uuid: staleDialUuid, info: CallInfo.newOutgoingCallInfo(addr: nil, isSas: false, displayName: "Stale", isVideo: false, isConference: false))
		mirror.track(uuid: staleReferUuid, info: CallInfo.newIncomingCallInfo(callId: "cid-ref-from"))
		let rekeyRes = mirror.rekey(uuid: staleReferUuid, to: "")
		XCTAssertTrue(rekeyRes.updated)
		XCTAssertNil(rekeyRes.displaced)

		// Now user dials a new real call with realDialUuid.
		mirror.track(uuid: realDialUuid, info: CallInfo.newOutgoingCallInfo(addr: nil, isSas: false, displayName: "Real", isVideo: false, isConference: false))
		let resolved = mirror.resolveOutgoing(callId: "cid-real", preferredUuid: realDialUuid)
		XCTAssertEqual(resolved, .startedConnecting(realDialUuid, displaced: nil))
		XCTAssertEqual(mirror.uuid(forCallId: "cid-real"), realDialUuid)
		XCTAssertEqual(mirror.callId(for: realDialUuid), "cid-real")

		// Meanwhile, an autonomous REFER target (preferredUuid == nil) binds staleReferUuid (not staleDialUuid!).
		let resolvedRef = mirror.resolveOutgoing(callId: "cid-ref-to", preferredUuid: nil)
		XCTAssertEqual(resolvedRef, .startedConnecting(staleReferUuid, displaced: nil))
		XCTAssertEqual(mirror.uuid(forCallId: "cid-ref-to"), staleReferUuid)
		// Stale dialed UUID was never bound to the REFER target.
		XCTAssertEqual(mirror.callId(for: staleDialUuid), "")
	}

	func testRealCallIdCollisionDisplacesOlderUuidInTrackAndRekey() {
		let mirror = CallKitCallMirror()
		let uuid1 = UUID()
		let uuid2 = UUID()

		XCTAssertNil(mirror.track(uuid: uuid1, info: CallInfo.newIncomingCallInfo(callId: "cid-dup")))
		let displaced = mirror.track(uuid: uuid2, info: CallInfo.newIncomingCallInfo(callId: "cid-dup"))

		XCTAssertEqual(displaced, uuid1)
		XCTAssertNil(mirror.info(for: uuid1))
		XCTAssertEqual(mirror.uuid(forCallId: "cid-dup"), uuid2)
		XCTAssertEqual(mirror.callId(for: uuid2), "cid-dup")

		// Rekeying uuid3 onto "cid-dup" displaces uuid2 cleanly.
		let uuid3 = UUID()
		mirror.track(uuid: uuid3, info: CallInfo.newIncomingCallInfo(callId: "cid-other"))
		let rekeyDisplaced = mirror.rekey(uuid: uuid3, to: "cid-dup")
		XCTAssertTrue(rekeyDisplaced.updated)
		XCTAssertEqual(rekeyDisplaced.displaced, uuid2)
		XCTAssertNil(mirror.info(for: uuid2))
		XCTAssertEqual(mirror.uuid(forCallId: "cid-dup"), uuid3)
		XCTAssertNil(mirror.uuid(forCallId: "cid-other"))
	}

	func testRetrackingSameUuidClearsPreviousCallIdMapping() {
		let mirror = CallKitCallMirror()
		let uuid = UUID()

		mirror.track(uuid: uuid, info: CallInfo.newIncomingCallInfo(callId: "cid-old"))
		let displaced = mirror.track(uuid: uuid, info: CallInfo.newIncomingCallInfo(callId: "cid-new"))

		XCTAssertNil(displaced)
		XCTAssertNil(mirror.uuid(forCallId: "cid-old"))
		XCTAssertEqual(mirror.uuid(forCallId: "cid-new"), uuid)
	}

	func testRekeyMissingUuidFailsGracefullyWithoutCrashing() {
		let mirror = CallKitCallMirror()
		let missing = mirror.rekey(uuid: UUID(), to: "cid-missing")
		XCTAssertFalse(missing.updated)
		XCTAssertNil(missing.displaced)
	}

	func testAlreadyBoundOutgoingCallMarksStartedConnectingOnceWithoutLosingCallId() {
		let mirror = CallKitCallMirror()
		let uuid = UUID()
		let info = CallInfo.newOutgoingCallInfo(
			addr: nil,
			isSas: false,
			displayName: "Conf",
			isVideo: true,
			isConference: true,
			callId: "cid-conf"
		)
		mirror.track(uuid: uuid, info: info)

		XCTAssertEqual(mirror.resolveOutgoing(callId: "cid-conf", preferredUuid: uuid), .startedConnecting(uuid, displaced: nil))
		// Second call returns .alreadyBound (reported only once).
		XCTAssertEqual(mirror.resolveOutgoing(callId: "cid-conf", preferredUuid: uuid), .alreadyBound(uuid))
		// Call-id stays bound the entire time so CXEndCallAction always finds the core call.
		XCTAssertEqual(mirror.callId(for: uuid), "cid-conf")
		XCTAssertEqual(mirror.uuid(forCallId: "cid-conf"), uuid)

		// Connected flag transitions atomically once.
		XCTAssertTrue(mirror.markOutgoingConnected(uuid: uuid))
		XCTAssertFalse(mirror.markOutgoingConnected(uuid: uuid))
	}

	func testSnapshotEntriesAndForgetAll() {
		let mirror = CallKitCallMirror()
		let u1 = UUID()
		let u2 = UUID()
		mirror.track(uuid: u1, info: CallInfo.newIncomingCallInfo(callId: "cid-1"))
		mirror.track(uuid: u2, info: CallInfo.newOutgoingCallInfo(addr: nil, isSas: false, displayName: "Out", isVideo: false, isConference: false))

		let snapshot = mirror.snapshotEntries()
		XCTAssertEqual(snapshot.count, 2)
		XCTAssertTrue(snapshot.contains { $0.uuid == u1 && $0.callId == "cid-1" })
		XCTAssertTrue(snapshot.contains { $0.uuid == u2 && $0.callId == "" })

		mirror.forgetAll()
		XCTAssertTrue(mirror.snapshotEntries().isEmpty)
		XCTAssertNil(mirror.info(for: u1))
		XCTAssertNil(mirror.info(for: u2))
		XCTAssertNil(mirror.pendingUnboundUuid())
	}

	func testCallStateGenerationAndResetCallStateSkipStaleAndHonorUnconditionalReset() {
		let generation = CallStateGeneration()
		let g0 = generation.current
		XCTAssertTrue(generation.matches(g0))

		let g1 = generation.bump()
		XCTAssertNotEqual(g0, g1)
		XCTAssertFalse(generation.matches(g0))
		XCTAssertTrue(generation.matches(g1))

		// Verify TelecomManager.resetCallState honors expectedGeneration vs nil on main queue (#46).
		let tm = TelecomManager.shared
		let staleGen = tm.callStateGeneration.current
		let activeGen = tm.markCallBecameActive()
		tm.callInProgress = true
		tm.callDisplayed = true

		// Stale teardown from prior call must NOT clear the active call's flags.
		tm.resetCallState(expectedGeneration: staleGen)
		let staleExp = expectation(description: "stale reset drained")
		DispatchQueue.main.async { staleExp.fulfill() }
		wait(for: [staleExp], timeout: 2.0)
		XCTAssertTrue(tm.callInProgress)
		XCTAssertTrue(tm.callDisplayed)

		// Matching generation teardown clears all flags cleanly.
		tm.resetCallState(expectedGeneration: activeGen)
		let clearExp = expectation(description: "matching reset drained")
		DispatchQueue.main.async { clearExp.fulfill() }
		wait(for: [clearExp], timeout: 2.0)
		XCTAssertFalse(tm.callInProgress)
		XCTAssertFalse(tm.callDisplayed)

		// Unconditional reset (expectedGeneration == nil, e.g. providerDidReset) clears regardless of generation.
		_ = tm.markCallBecameActive()
		tm.callInProgress = true
		tm.callDisplayed = true
		tm.resetCallState(expectedGeneration: nil)
		let resetExp = expectation(description: "unconditional reset drained")
		DispatchQueue.main.async { resetExp.fulfill() }
		wait(for: [resetExp], timeout: 2.0)
		XCTAssertFalse(tm.callInProgress)
		XCTAssertFalse(tm.callDisplayed)
	}
}
