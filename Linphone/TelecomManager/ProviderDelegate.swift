/*
 * Copyright (c) 2010-2020 Belledonne Communications SARL.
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
// swiftlint:disable line_length

import Foundation
import CallKit
import UIKit
import linphonesw
import AVFoundation
import os
import SwiftUI

struct CallInfo {
	var callId: String = ""
	var toAddr: Address?
	var isOutgoing = false
	var sasEnabled = false
	var startedConnecting = false
	var connected = false
	var displayName: String?
	var videoEnabled = false
	var isConference = false
	
	static func newIncomingCallInfo(callId: String) -> CallInfo {
		var callInfo = CallInfo()
		callInfo.callId = callId
		return callInfo
	}
	
	static func newOutgoingCallInfo(addr: Address?, isSas: Bool, displayName: String, isVideo: Bool, isConference: Bool, callId: String = "") -> CallInfo {
		var callInfo = CallInfo()
		callInfo.callId = callId
		callInfo.isOutgoing = true
		callInfo.sasEnabled = isSas
		callInfo.toAddr = addr
		callInfo.displayName = displayName
		callInfo.videoEnabled = isVideo
		callInfo.isConference = isConference
		return callInfo
	}
}

/// Outcome of resolving an outgoing call's SIP `callId` against `CallKitCallMirror`.
enum OutgoingCallResolution: Equatable {
	/// `callId` was already bound and `startedConnecting` was already reported.
	case alreadyBound(UUID)
	/// `callId` is bound to `uuid` and `startedConnecting` should now be reported to CallKit once.
	case startedConnecting(UUID, displaced: UUID?)
	/// No tracked CallKit call matches (e.g. an autonomous SIP REFER target before `referedFromCall` ends).
	case untracked
}

/// Thread-safe, value-returning mirror of CallKit's active calls (#44).
///
/// `CXProviderDelegate` callbacks run on the main queue while `TelecomManager` and liblinphone
/// callbacks run on the core queue. Keeping the backing maps `private` inside this dedicated type
/// makes unlocked access from `ProviderDelegate`, its extensions, or `TelecomManager` a compile-time
/// error, and returning value-type `CallInfo` snapshots eliminates unlocked `callId` reads.
///
/// User-dialed outgoing calls are paired by explicit `UUID` identity (carried from `CXStartCallAction`
/// into `CallAppData.callKitUuid` during synchronous `inviteAddressWithParams`) rather than by a
/// shared `""` sentinel or FIFO queue position. REFER-rekeyed UUIDs (`rekey(uuid, to: "")`) are kept
/// in a separate list so a stale dial or stale REFER can never hijack an unrelated call.
final class CallKitCallMirror {
	private let lock = NSLock()
	private var callInfos: [UUID: CallInfo] = [:]
	/// Invariant: keys are always non-empty `callId` strings.
	private var uuidsByCallId: [String: UUID] = [:]
	/// User-dialed outgoing UUIDs awaiting binding to their SIP `callId`.
	private var pendingDialedUuids: [UUID] = []
	/// REFER-rekeyed UUIDs (`rekey(uuid, to: "")`) awaiting an autonomous outgoing REFER target call.
	private var pendingReferredUuids: [UUID] = []

	/// Tracks `uuid` with `info`. If `info.callId` is non-empty and already mapped to a different
	/// UUID, that older UUID is evicted and returned so the caller can end it in CallKit outside the
	/// lock. Note: CallKit displacement only reports the displaced UUID ended to CallKit (it does not
	/// terminate a core call); this relies on liblinphone firing `.OutgoingInit` synchronously inside
	/// `inviteAddressWithParams` on the core queue so a displaced duplicate UUID never owns a distinct
	/// live core call.
	@discardableResult
	func track(uuid: UUID, info: CallInfo) -> UUID? {
		lock.lock()
		defer { lock.unlock() }

		removeUuidMappingsLocked(uuid: uuid)
		callInfos[uuid] = info

		if info.callId.isEmpty {
			if info.isOutgoing {
				pendingDialedUuids.append(uuid)
			}
			return nil
		}

		let displaced = displaceLocked(callId: info.callId, keeping: uuid)
		uuidsByCallId[info.callId] = uuid
		return displaced
	}

	/// Resolves an outgoing SIP `callId` in `.OutgoingInit/.OutgoingProgress/.OutgoingRinging/.OutgoingEarlyMedia`:
	/// 1. Checks `uuidsByCallId[callId]` FIRST so an already-bound call can never steal another call's pending UUID.
	/// 2. If `preferredUuid` (stamped on `CallAppData.callKitUuid` by `CXStartCallAction`/`doCall`) is tracked,
	///    binds that exact UUID to `callId` (immune to stale heads in `pendingDialedUuids`).
	/// 3. Otherwise, only when `preferredUuid == nil` (autonomous SIP REFER target), pops the oldest
	///    `pendingReferredUuids` entry and binds it to `callId`.
	/// 4. Otherwise returns `.untracked`.
	func resolveOutgoing(callId: String, preferredUuid: UUID?) -> OutgoingCallResolution {
		guard !callId.isEmpty else { return .untracked }
		lock.lock()
		defer { lock.unlock() }

		// 1. Already bound to this call-id: never steal another call's pending UUID.
		if let existingUuid = uuidsByCallId[callId] {
			if var info = callInfos[existingUuid], info.isOutgoing, !info.startedConnecting {
				info.startedConnecting = true
				callInfos[existingUuid] = info
				return .startedConnecting(existingUuid, displaced: nil)
			}
			return .alreadyBound(existingUuid)
		}

		// 2. Explicit UUID identity carried from CXStartCallAction -> doCall -> CallAppData.
		if let uuid = preferredUuid, var info = callInfos[uuid] {
			removeUuidMappingsLocked(uuid: uuid)
			info.callId = callId
			info.startedConnecting = true
			callInfos[uuid] = info
			let displaced = displaceLocked(callId: callId, keeping: uuid)
			uuidsByCallId[callId] = uuid
			return .startedConnecting(uuid, displaced: displaced)
		}

		// 3. Autonomous REFER target (no CXStartCallAction / preferredUuid): bind a REFER-rekeyed UUID.
		if preferredUuid == nil {
			while !pendingReferredUuids.isEmpty {
				let uuid = pendingReferredUuids.removeFirst()
				guard var info = callInfos[uuid] else { continue }
				info.callId = callId
				info.startedConnecting = true
				callInfos[uuid] = info
				let displaced = displaceLocked(callId: callId, keeping: uuid)
				uuidsByCallId[callId] = uuid
				return .startedConnecting(uuid, displaced: displaced)
			}
		}

		return .untracked
	}

	/// Atomically marks an outgoing call as connected if it was not yet connected.
	func markOutgoingConnected(uuid: UUID) -> Bool {
		lock.lock()
		defer { lock.unlock() }

		guard var info = callInfos[uuid], info.isOutgoing, !info.connected else {
			return false
		}
		info.connected = true
		callInfos[uuid] = info
		return true
	}

	/// Rekeys an existing CallKit `uuid` to `newCallId` (used on SIP REFER).
	/// If `newCallId` is empty, moves `uuid` into `pendingReferredUuids` without displacing or
	/// polluting `pendingDialedUuids`. Returns `(false, nil)` safely if `uuid` is no longer tracked.
	@discardableResult
	func rekey(uuid: UUID, to newCallId: String) -> (updated: Bool, displaced: UUID?) {
		lock.lock()
		defer { lock.unlock() }

		guard var info = callInfos[uuid] else {
			return (false, nil)
		}

		removeUuidMappingsLocked(uuid: uuid)
		info.callId = newCallId
		callInfos[uuid] = info

		if newCallId.isEmpty {
			pendingReferredUuids.append(uuid)
			return (true, nil)
		}

		let displaced = displaceLocked(callId: newCallId, keeping: uuid)
		uuidsByCallId[newCallId] = uuid
		return (true, displaced)
	}

	/// Atomically removes `uuid` and returns its last `CallInfo` snapshot, if tracked.
	@discardableResult
	func forget(uuid: UUID) -> CallInfo? {
		lock.lock()
		defer { lock.unlock() }

		removeUuidMappingsLocked(uuid: uuid)
		return callInfos.removeValue(forKey: uuid)
	}

	/// Atomically removes the entry mapped to a non-empty `callId` and returns `(uuid, info)`.
	@discardableResult
	func forget(callId: String) -> (uuid: UUID, info: CallInfo?)? {
		guard !callId.isEmpty else { return nil }
		lock.lock()
		defer { lock.unlock() }

		guard let uuid = uuidsByCallId.removeValue(forKey: callId) else {
			return nil
		}
		pendingDialedUuids.removeAll { $0 == uuid }
		pendingReferredUuids.removeAll { $0 == uuid }
		let info = callInfos.removeValue(forKey: uuid)
		return (uuid, info)
	}

	func forgetAll() {
		lock.lock()
		defer { lock.unlock() }

		uuidsByCallId.removeAll()
		callInfos.removeAll()
		pendingDialedUuids.removeAll()
		pendingReferredUuids.removeAll()
	}

	func info(for uuid: UUID) -> CallInfo? {
		lock.lock()
		defer { lock.unlock() }
		return callInfos[uuid]
	}

	func callId(for uuid: UUID) -> String? {
		lock.lock()
		defer { lock.unlock() }
		return callInfos[uuid]?.callId
	}

	func uuid(forCallId callId: String) -> UUID? {
		guard !callId.isEmpty else { return nil }
		lock.lock()
		defer { lock.unlock() }
		return uuidsByCallId[callId]
	}

	func pendingUnboundUuid(preferredUuid: UUID? = nil) -> UUID? {
		lock.lock()
		defer { lock.unlock() }
		if let preferred = preferredUuid, callInfos[preferred] != nil {
			return preferred
		}
		return pendingDialedUuids.first ?? pendingReferredUuids.first
	}

	func snapshotEntries() -> [(uuid: UUID, callId: String)] {
		lock.lock()
		defer { lock.unlock() }
		return callInfos.map { ($0.key, $0.value.callId) }
	}

	private func removeUuidMappingsLocked(uuid: UUID) {
		if let existingCallId = callInfos[uuid]?.callId, !existingCallId.isEmpty, uuidsByCallId[existingCallId] == uuid {
			uuidsByCallId.removeValue(forKey: existingCallId)
		}
		pendingDialedUuids.removeAll { $0 == uuid }
		pendingReferredUuids.removeAll { $0 == uuid }
	}

	private func displaceLocked(callId: String, keeping uuid: UUID) -> UUID? {
		guard let oldUuid = uuidsByCallId[callId], oldUuid != uuid else {
			return nil
		}
		callInfos.removeValue(forKey: oldUuid)
		pendingDialedUuids.removeAll { $0 == oldUuid }
		pendingReferredUuids.removeAll { $0 == oldUuid }
		return oldUuid
	}
}

/// Lock-protected monotonic generation counter tracking call activation and resets (#46).
/// Teardown blocks dispatched from the core queue capture the current generation alongside
/// `core.callsNb == 0` and verify it on the main queue before clearing UI flags, so a newer call
/// answered or started in the gap can never have `callInProgress` / `callDisplayed` wiped out.
final class CallStateGeneration {
	private let lock = NSLock()
	private var value: UInt64 = 0

	var current: UInt64 {
		lock.lock()
		defer { lock.unlock() }
		return value
	}

	@discardableResult
	func bump() -> UInt64 {
		lock.lock()
		defer { lock.unlock() }
		value &+= 1
		return value
	}

	func matches(_ expected: UInt64) -> Bool {
		lock.lock()
		defer { lock.unlock() }
		return value == expected
	}
}

/*
 * A delegate to support callkit.
 */
class ProviderDelegate: NSObject {
	let provider: CXProvider
	private let mirror = CallKitCallMirror()
	
	override init() {
		provider = CXProvider(configuration: ProviderDelegate.providerConfiguration)
		super.init()
		provider.setDelegate(self, queue: nil)
	}

	// MARK: - Owned CallKit mirror surface (#44)

	func trackCall(uuid: UUID, info: CallInfo) {
		if let displaced = mirror.track(uuid: uuid, info: info) {
			Log.warn("CallKit: call-id [\(info.callId)] already mapped to UUID [\(displaced.description)]; ending displaced CallKit call")
			endCall(uuid: displaced)
		}
	}

	func resolveOutgoingCall(callId: String, preferredUuid: UUID?) -> OutgoingCallResolution {
		let resolution = mirror.resolveOutgoing(callId: callId, preferredUuid: preferredUuid)
		if case let .startedConnecting(_, displaced) = resolution, let displaced = displaced {
			Log.warn("CallKit: binding call-id [\(callId)] displaced UUID [\(displaced.description)]; ending displaced CallKit call")
			endCall(uuid: displaced)
		}
		return resolution
	}

	func markOutgoingConnected(uuid: UUID) -> Bool {
		mirror.markOutgoingConnected(uuid: uuid)
	}

	@discardableResult
	func rekeyCall(uuid: UUID, to callId: String) -> Bool {
		let result = mirror.rekey(uuid: uuid, to: callId)
		if let displaced = result.displaced {
			Log.warn("CallKit: rekeying UUID [\(uuid.description)] to call-id [\(callId)] displaced UUID [\(displaced.description)]; ending displaced CallKit call")
			endCall(uuid: displaced)
		}
		return result.updated
	}

	@discardableResult
	func forgetCall(uuid: UUID) -> CallInfo? {
		mirror.forget(uuid: uuid)
	}

	@discardableResult
	func forgetCall(callId: String) -> (uuid: UUID, info: CallInfo?)? {
		mirror.forget(callId: callId)
	}

	func forgetAllCalls() {
		mirror.forgetAll()
	}

	func callInfo(for uuid: UUID) -> CallInfo? {
		mirror.info(for: uuid)
	}

	func callId(for uuid: UUID) -> String? {
		mirror.callId(for: uuid)
	}

	func uuid(forCallId callId: String) -> UUID? {
		mirror.uuid(forCallId: callId)
	}

	func pendingOutgoingUuid(preferredUuid: UUID? = nil) -> UUID? {
		mirror.pendingUnboundUuid(preferredUuid: preferredUuid)
	}

	func snapshotCallEntries() -> [(uuid: UUID, callId: String)] {
		mirror.snapshotEntries()
	}
	
	static var providerConfiguration: CXProviderConfiguration {
		let providerConfiguration = CXProviderConfiguration()
		// providerConfiguration.ringtoneSound = ConfigManager.instance().lpConfigBoolForKey(key: "use_device_ringtone") ? nil : "notes_of_the_optimistic.caf"
		providerConfiguration.supportsVideo = true
		providerConfiguration.iconTemplateImageData = UIImage(named: "linphone")?.pngData()
		providerConfiguration.supportedHandleTypes = [.generic, .phoneNumber, .emailAddress]
		
		providerConfiguration.maximumCallsPerCallGroup = 10
		providerConfiguration.maximumCallGroups = 10
		
		// not show app's calls in tel's history
		// providerConfiguration.includesCallsInRecents = YES;
		
		return providerConfiguration
	}
	
	static func callKitHandle(for raw: String) -> CXHandle {
		if let e164 = PhoneNumberDisplayFormatter.e164ForCallKit(raw) {
			return CXHandle(type: .phoneNumber, value: e164)
		}
		return CXHandle(type: .generic, value: raw)
	}

	func reportIncomingCall(call: Call?, uuid: UUID, handle: String, hasVideo: Bool, displayName: String) {
		let update = CXCallUpdate()
		update.remoteHandle = Self.callKitHandle(for: handle)
		update.hasVideo = hasVideo
		update.localizedCallerName = displayName
		
		let callId = self.callId(for: uuid) ?? ""
		
		/*
		 if (ConfigManager.instance().config?.hasEntry(section: "app", key: "max_calls") == 1)  { // moved from misc to app section intentionally upon app start or remote configuration
		 if let maxCalls = ConfigManager.instance().config?.getInt(section: "app",key: "max_calls",defaultValue: 10), Core.get().callsNb > maxCalls {
		 Log.directLog(BCTBX_LOG_MESSAGE, text: "CallKit: declining call, as max calls (\(maxCalls)) reached  call-id: [\(String(describing: callId))] and UUID: [\(uuid.description)]")
		 decline(uuid: uuid)
		 
		 CoreContext.shared.doOnCoreQueue(synchronous: true) { core in
		 try? call?.decline(reason: .Busy)
		 }
		 return
		 }
		 }
		 */
		
		Log.info("CallKit: report new incoming call with call-id: [\(callId)] and UUID: [\(uuid.description)]")
		// TelecomManager.instance().setHeldOtherCalls(exceptCallid: callId ?? "") // ALREADY COMMENTED ON LINPHONE-IPHONE 5.2
		provider.reportNewIncomingCall(with: uuid, update: update) { error in
			if error == nil {
				if TelecomManager.shared.endCallkit {
					CoreContext.shared.doOnCoreQueue(synchronous: true) { core in
						let call = core.getCallByCallid(callId: callId)
						if call?.state == .PushIncomingReceived {
							try? call?.terminate()
						}
					}
				}
			} else {
				Log.error("CallKit: cannot complete incoming call with call-id: [\(callId)] and UUID: [\(uuid.description)] from [\(handle)] caused by [\(error!.localizedDescription)]")
				let code = (error as NSError?)?.code
				let reason: Reason
				switch code {
				case CXErrorCodeIncomingCallError.filteredByDoNotDisturb.rawValue:
					reason = Reason.Busy	// This answer is only for this device. Using Reason.DoNotDisturb will make all other end point stop ringing.
				case CXErrorCodeIncomingCallError.filteredByBlockList.rawValue:
					reason = Reason.DoNotDisturb
				default:
					reason = Reason.Unknown
				}
				// CallKit refused the incoming call, so drop the mirror entry rather than leaking it (#44).
				self.forgetCall(uuid: uuid)
				CoreContext.shared.doOnCoreQueue(synchronous: true) { _ in
					try? call?.decline(reason: reason)
				}
			}
		}
	}
	
	/// Do not disturb (#22): PushKit requires every VoIP push to be reported to CallKit, so report
	/// the call and end it as unanswered as soon as CallKit has it. The call is not added to
	/// uuids/callInfos, so no CallKit action (answer, end) can reach the core for it; the core call
	/// itself is declined with Busy when its INVITE arrives.
	func reportIncomingCallAndEndForDoNotDisturb(uuid: UUID, callId: String) {
		let update = CXCallUpdate()
		update.remoteHandle = CXHandle(type: .generic, value: "Calling")
		update.hasVideo = false
		update.localizedCallerName = "Calling"

		Log.info("CallKit: Do not disturb is on, reporting call-id: [\(callId)] with UUID: [\(uuid.description)] and ending it at once")
		provider.reportNewIncomingCall(with: uuid, update: update) { error in
			if let error = error {
				// CallKit refused the call itself (for example iOS Focus), so there is nothing to end.
				Log.info("CallKit: Do not disturb call-id: [\(callId)] was not reported: [\(error.localizedDescription)]")
				return
			}
			self.decline(uuid: uuid)
		}
	}

	func updateCall(uuid: UUID, handle: String, hasVideo: Bool = false, displayName: String) {
		let update = CXCallUpdate()
		update.remoteHandle = Self.callKitHandle(for: handle)
		update.localizedCallerName = displayName
		update.hasVideo = hasVideo
		provider.reportCall(with: uuid, updated: update)
	}
	
	func reportOutgoingCallStartedConnecting(uuid: UUID) {
		provider.reportOutgoingCall(with: uuid, startedConnectingAt: nil)
	}
	
	func reportOutgoingCallConnected(uuid: UUID) {
		provider.reportOutgoingCall(with: uuid, connectedAt: nil)
	}
	
	/// Reports to CallKit that a call ended without a CXEndCallAction. The reason is what the system
	/// shows in Recents, so pass .remoteEnded when the other side (or the network) ended a call that
	/// was otherwise fine; .failed is kept as the default for the registration-loss path (#47).
	func endCall(uuid: UUID, reason: CXCallEndedReason = .failed) {
		Log.info("CallKit: reporting call [\(uuid.description)] ended, reason [\(reason.rawValue)]")
		provider.reportCall(with: uuid, endedAt: .init(), reason: reason)
	}
	
	func decline(uuid: UUID) {
		provider.reportCall(with: uuid, endedAt: .init(), reason: .unanswered)
	}
	
	func endCallNotExist(uuid: UUID, timeout: DispatchTime) {
		DispatchQueue.main.asyncAfter(deadline: timeout) {
			CoreContext.shared.doOnCoreQueue(synchronous: true) { core in
				guard let callId = self.callId(for: uuid) else {
					// callkit already ended
					return
				}
				if callId.isEmpty || core.getCallByCallid(callId: callId) == nil {
					Log.info("CallKit: terminate call with call-id: \(callId) and UUID: \(uuid) which does not exist.")
					self.forgetCall(uuid: uuid)
					self.endCall(uuid: uuid)
				}
			}
		}
	}
}

// MARK: - CXProviderDelegate
extension ProviderDelegate: CXProviderDelegate {
	func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
		
		let uuid = action.callUUID
		// Atomically pop from the mirror so rekey() on the core queue cannot race with reading callId (#44).
		let callId = forgetCall(uuid: uuid)?.callId
		
		CoreContext.shared.doOnCoreQueue { core in
			if let callId = callId, !callId.isEmpty, let call = core.getCallByCallid(callId: callId) {
				TelecomManager.shared.terminateCall(call: call)
				Log.info("CallKit: Call ended with call-id: \(callId) and UUID: \(uuid.description).")
			}
			action.fulfill()
		}
	}
	
	func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
		let uuid = action.callUUID
		let callInfo = callInfo(for: uuid)
		let callId = callInfo?.callId ?? ""
		
		// An answer can arrive after the call has already ended, in which case its CallInfo is gone.
		// Setting callInProgress on that path latches it: nothing clears it without a further call
		// state change, and none is coming for a call that no longer exists.
		if callInfo == nil {
			Log.error("CallKit: answer for UUID [\(uuid.description)] has no live call, failing the action.")
			action.fail()
			// The caller hung up before the answer landed: not a failure of this device
			endCall(uuid: uuid, reason: .remoteEnded)
			return
		}
		
		let answerGen = TelecomManager.shared.markCallBecameActive()
		if TelecomManager.shared.callInProgress == false {
			DispatchQueue.main.async {
				withAnimation {
					TelecomManager.shared.callInProgress = true
					TelecomManager.shared.callDisplayed = true
				}
			}
		}
		CoreContext.shared.doOnCoreQueue { core in
			Log.info("CallKit: answer call with call-id: \(String(describing: callId)) and UUID: \(uuid.description).")
			
			guard !callId.isEmpty, let call = core.getCallByCallid(callId: callId) else {
				Log.error("CallKit: answer for call-id [\(callId)] and UUID [\(uuid.description)] found no live core call, failing the action.")
				self.forgetCall(uuid: uuid)
				action.fail()
				self.endCall(uuid: uuid, reason: .remoteEnded)
				if core.callsNb == 0 {
					TelecomManager.shared.resetCallState(expectedGeneration: answerGen)
				}
				return
			}
			
			let callLogIsNil = call.callLog != nil
			
			let videoEnabledTmp = call.params?.videoEnabled
			let wasConferenceTmp = call.callLog?.wasConference()
			
			DispatchQueue.main.async {
				if UIApplication.shared.applicationState != .active {
					TelecomManager.shared.backgroundContextCall = call
					if callLogIsNil {
						TelecomManager.shared.backgroundContextCameraIsEnabled = videoEnabledTmp == true || wasConferenceTmp == true
					} else {
						TelecomManager.shared.backgroundContextCameraIsEnabled = videoEnabledTmp == true
					}
					
					if #available(iOS 16.0, *) {
						if call.cameraEnabled == true {
							call.cameraEnabled = AVCaptureSession().isMultitaskingCameraAccessSupported
						}
					} else {
						call.cameraEnabled = false // Disable camera while app is not on foreground
					}
				}
			}
			TelecomManager.shared.callkitAudioSessionActivated = false
			core.configureAudioSession()
			
			TelecomManager.shared.acceptCall(core: core, call: call, hasVideo: call.params?.videoEnabled ?? false)
			
			action.fulfill()
		}
	}
	
	func provider(_ provider: CXProvider, perform action: CXSetHeldCallAction) {
		let uuid = action.callUUID
		let callId = callId(for: uuid) ?? ""
		
		CoreContext.shared.doOnCoreQueue { core in
			let call = core.getCallByCallid(callId: callId)
			
			if call == nil {
				Log.error("CXSetHeldCallAction: no call !")
				action.fail()
				return
			}
			
			do {
				if call?.conference != nil && action.isOnHold {
					_ = call?.conference?.leave()
					Log.info("CallKit: call-id: [\(callId)] leaving conference")
					NotificationCenter.default.post(name: Notification.Name("LinphoneCallUpdate"), object: self)
					action.fulfill()
				} else {
					let state = action.isOnHold ? "Paused" : "Resumed"
					Log.info("CallKit: Call  with call-id: [\(callId)] and UUID: [\(uuid)] paused status changed to: [\(state)]")
					if action.isOnHold {
						TelecomManager.shared.speakerBeforePause = AudioRouteUtils.isSpeakerAudioRouteCurrentlyUsed(core: core, call: call)
						try call!.pause()
						// fullfill() the action now to indicate to Callkit that this call is no longer active, even if the
						// SIP transaction is not completed yet. At this stage, the media streams are off.
						// If callkit is not aware that the pause action is completed, it will terminate this call if we
						// attempt to resume another one.
						action.fulfill()
					} else {
						if call != nil && call?.conference != nil && core.callsNb > 1 {
							_ = call!.conference!.enter()
							TelecomManager.shared.actionToFulFill = action
						} else {
							try call!.resume()
							// We'll notify callkit that the action is fulfilled when receiving the 200Ok, which is the point
							// where we actually start the media streams.
							TelecomManager.shared.actionToFulFill = action
							// HORRIBLE HACK HERE - PLEASE APPLE FIX THIS !!
							// When resuming a SIP call after a native call has ended remotely, didActivate: audioSession
							// is never called.
							// It looks like in this case, it is implicit.
							// As a result we have to notify the Core that the AudioSession is active.
							// The SpeakerBox demo application written by Apple exhibits this behavior.
							// https://developer.apple.com/documentation/callkit/making_and_receiving_voip_calls_with_callkit
							// We can clearly see there that startAudio() is called immediately in the CXSetHeldCallAction
							// handler, while it is called from didActivate: audioSession otherwise.
							// Callkit's design is not consistent, or its documentation imcomplete, wich is somewhat disapointing.
							//
							
							Log.info("Assuming AudioSession is active when executing a CXSetHeldCallAction with isOnHold=false.")
							core.activateAudioSession(activated: true)
							TelecomManager.shared.callkitAudioSessionActivated = true
						}
					}
				}
			} catch {
				Log.error("CallKit: Call set held (paused or resumed) \(uuid) failed because \(error)")
				action.fail()
			}
		}
	}
	
	func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
		let uuid = action.callUUID
		let callInfo = callInfo(for: uuid)
		let update = CXCallUpdate()
		update.remoteHandle = action.handle
		update.localizedCallerName = callInfo?.displayName
		self.provider.reportCall(with: action.callUUID, updated: update)
		
		let addr = callInfo?.toAddr
		if addr == nil {
			Log.info("CallKit: can not call a null address!")
			forgetCall(uuid: uuid)
			action.fail()
			CoreContext.shared.doOnCoreQueue { core in
				if core.callsNb == 0 {
					TelecomManager.shared.resetCallState(expectedGeneration: TelecomManager.shared.callStateGeneration.current)
				}
			}
		} else {
			CoreContext.shared.doOnCoreQueue { core in
				do {
					core.configureAudioSession()
					try TelecomManager.shared.doCall(core: core, addr: addr!, isSas: callInfo?.sasEnabled ?? false, isVideo: callInfo?.videoEnabled ?? false, isConference: callInfo?.isConference ?? false, callKitUuid: uuid)
					action.fulfill()
				} catch {
					Log.info("CallKit: Call started failed because \(error)")
					// CallKit drops the call on fail(), so drop the mirror entry through the locked surface (#44).
					self.forgetCall(uuid: uuid)
					action.fail()
					TelecomManager.shared.reportOutgoingCallRefused(core: core)
				}
			}
		}
	}
	
	func provider(_ provider: CXProvider, perform action: CXSetGroupCallAction) {
		CoreContext.shared.doOnCoreQueue { core in
			Log.info("CallKit: Call grouped callUUid : \(action.callUUID) with callUUID: \(String(describing: action.callUUIDToGroupWith)).")
			TelecomManager.shared.addAllToLocalConference(core: core)
			action.fulfill()
		}
	}
	
	func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
		let uuid = action.callUUID
		let callId = callId(for: uuid)
		CoreContext.shared.doOnCoreQueue { core in
			Log.info( "CallKit: Call \(action.isMuted ? "muted" : "unmuted") with call-id: \(String(describing: callId)) an UUID: \(uuid.description).")
			let call = (callId != nil && !callId!.isEmpty) ? core.getCallByCallid(callId: callId!) : nil
			TelecomManager.shared.applyMicMuted(core: core, call: call ?? core.currentCall, muted: action.isMuted)
			action.fulfill()
		}
	}
	
	func provider(_ provider: CXProvider, perform action: CXPlayDTMFCallAction) {
		let uuid = action.callUUID
		let callId = callId(for: uuid) ?? ""
		
		CoreContext.shared.doOnCoreQueue { core in
			Log.info("CallKit: Call send dtmf with call-id: \(callId) an UUID: \(uuid.description).")
			if !callId.isEmpty, let call = core.getCallByCallid(callId: callId) {
				let digit = (action.digits.cString(using: String.Encoding.utf8)?[0])!
				do {
					try call.sendDtmf(dtmf: digit)
				} catch {
					Log.error("CallKit: Call send dtmf \(uuid) failed because \(error)")
				}
			}
			action.fulfill()
		}
	}
	
	func provider(_ provider: CXProvider, timedOutPerforming action: CXAction) {
		let uuid = action.uuid
		let callId = callId(for: uuid)
		Log.error("CallKit: Call time out with call-id: \(String(describing: callId)) an UUID: \(uuid.description).")
		action.fulfill()
	}
	
	func providerDidReset(_ provider: CXProvider) {
		Log.info("CallKit: did reset.")
		// CallKit has dropped every call it held, so anything left in the mirror is unreachable.
		forgetAllCalls()
		// actionToFulFill holds a CXCallAction from a transaction CallKit has just discarded.
		TelecomManager.shared.actionToFulFill = nil
		// CallKit's contract is that the app ends its calls on reset. Without this a core call keeps
		// running with audio, unreachable from CallKit and no longer holding callInProgress, so the
		// next backgrounding can stop the core under it.
		CoreContext.shared.doOnCoreQueue { core in
			do {
				try core.terminateAllCalls()
			} catch {
				Log.error("CallKit: terminateAllCalls after provider reset failed because \(error)")
			}
		}
		TelecomManager.shared.resetCallState(expectedGeneration: nil)
	}
	
	func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
		CoreContext.shared.doOnCoreQueue { core in
			Log.info("CallKit: audio session activated.")
			core.activateAudioSession(activated: true)
			TelecomManager.shared.callkitAudioSessionActivated = true
		}
	}
	
	func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
		CoreContext.shared.doOnCoreQueue { core in
			Log.info("CallKit: audio session deactivated.")
			core.activateAudioSession(activated: false)
			TelecomManager.shared.callkitAudioSessionActivated = nil
		}
	}
}
// swiftlint:enable line_length
