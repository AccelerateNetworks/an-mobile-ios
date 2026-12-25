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
// swiftlint:disable cyclomatic_complexity
// swiftlint:disable line_length
// swiftlint:disable type_body_length

import Foundation
import linphonesw
import UserNotifications
import os
import CallKit
import AVFoundation
import SwiftUI

class CallAppData: NSObject {
	var batteryWarningShown = false
	var videoRequested = false /*set when user has requested for video*/
	var isConference = false
	/// Explicit CallKit UUID paired to this outgoing call during synchronous inviteAddressWithParams (#44).
	var callKitUuid: UUID?
}

enum CallStartError: Error {
	case inviteRefusedByCore(String)
}

class TelecomManager: ObservableObject {
	static let shared = TelecomManager()
	static var uuidReplacedCall: String?
	
	let providerDelegate: ProviderDelegate // to support callkit
	let callController: CXCallController // to support callkit
	let callStateGeneration = CallStateGeneration()
	
	@Published var callInProgress: Bool = false
	@Published var callDisplayed: Bool = true
	@Published var callStarted: Bool = false
	@Published var outgoingCallStarted: Bool = false
	@Published var remoteConfVideo: Bool = false
	@Published var isRecordingByRemote: Bool = false
	@Published var isPausedByRemote: Bool = false
	@Published var refreshCallViewModel: Bool = false
	@Published var remainingCall: Bool = false
	@Published var callConnected: Bool = false
	@Published var meetingWaitingRoomDisplayed: Bool = false
	@Published var meetingWaitingRoomSelected: Address?
	@Published var meetingWaitingRoomName: String = ""
	@Published var participantsInvited: Bool = false
	
	var actionToFulFill: CXCallAction?
	var callkitAudioSessionActivated: Bool?
	var nextCallIsTransfer: Bool = false
	var speakerBeforePause: Bool = false
	var endCallkit: Bool = false
	var endCallKitReplacedCall: Bool = true
	
	var backgroundContextCall: Call?
	var backgroundContextCameraIsEnabled: Bool = false
	
	var referedFromCall: String?
	var referedToCall: String?
	/// Core-queue-confined UUID currently being started via `doCall` -> `inviteAddressWithParams` (#44).
	private var startingCallKitUuid: UUID?
	/// Call-ids of incoming calls turned away for Do not disturb (#22). Only touched on the core queue.
	var doNotDisturbCallIds: Set<String> = []
	var actionsToPerformOnceWhenCoreIsOn: [(() -> Void)] = []
	
	private init() {
		providerDelegate = ProviderDelegate()
		callController = CXCallController()
	}
	
	func addAllToLocalConference(core: Core) {
		// TODO
	}
	
	static func getAppData(sCall: Call) -> CallAppData? {
		if sCall.userData == nil {
			return nil
		}
		return Unmanaged<CallAppData>.fromOpaque(sCall.userData!).takeUnretainedValue()
	}
	static func setAppData(sCall: Call, appData: CallAppData?) {
		if sCall.userData != nil {
			Unmanaged<CallAppData>.fromOpaque(sCall.userData!).release()
		}
		if appData == nil {
			sCall.userData = nil
		} else {
			sCall.userData = UnsafeMutableRawPointer(Unmanaged.passRetained(appData!).toOpaque())
		}
	}
	
	func startCallCallKit(core: Core, addr: Address?, isSas: Bool, isVideo: Bool, isConference: Bool = false) throws {
		if addr == nil {
			Log.info("Can not start a call with null address!")
			return
		}

		if TelecomManager.callKitEnabled(core: core) {// && !nextCallIsTransfer != true {
			let uuid = UUID()
			let name = addr?.asStringUriOnly() ?? "Unknown"
			let handle = ProviderDelegate.callKitHandle(for: addr?.asStringUriOnly() ?? "")
			let startCallAction = CXStartCallAction(call: uuid, handle: handle)
			let transaction = CXTransaction(action: startCallAction)
			
			let callInfo = CallInfo.newOutgoingCallInfo(addr: addr!, isSas: isSas, displayName: name, isVideo: isVideo, isConference: isConference)
			providerDelegate.trackCall(uuid: uuid, info: callInfo)
			let startGen = markCallBecameActive()
			
			setHeldOtherCalls(core: core, exceptCallid: "")
			requestTransaction(transaction, action: "startCall") { error in
				guard error != nil else { return }
				// CallKit rejected the startCall transaction, so CXStartCallAction will never run.
				// Drop the pending mirror entry and reset UI flags if no other call is live (#44, #46).
				self.providerDelegate.forgetCall(uuid: uuid)
				CoreContext.shared.doOnCoreQueue { core in
					if core.callsNb == 0 {
						self.resetCallState(expectedGeneration: startGen)
					}
				}
			}
			DispatchQueue.main.async {
				withAnimation {
					self.callDisplayed = true
				}
			}
		} else {
			try doCall(core: core, addr: addr!, isSas: isSas, isVideo: isVideo, isConference: isConference)
		}
	}
	
	func setHeldOtherCalls(core: Core, exceptCallid: String) {
		for call in core.calls {
			if call.callLog?.callId != exceptCallid && call.state != .Paused && call.state != .Pausing && call.state != .PausedByRemote {
				setHeld(call: call, hold: true)
			} else if call.callLog?.callId == exceptCallid && (call.state == .Paused || call.state == .Pausing || call.state == .PausedByRemote) {
				setHeld(call: call, hold: true)
			}
		}
	}
	
	func setHeld(call: Call, hold: Bool) {
		
#if targetEnvironment(simulator)
		if hold {
			try?call.pause()
		} else {
			try?call.resume()
		}
#else
		let callid = call.callLog?.callId ?? ""
		let uuid = providerDelegate.uuid(forCallId: callid)
		if uuid == nil {
			Log.error("Can not find correspondant call to set held.")
			return
		}
		let setHeldAction = CXSetHeldCallAction(call: uuid!, onHold: hold)
		let transaction = CXTransaction(action: setHeldAction)
		requestTransaction(transaction, action: "setHeld")
#endif
	}
	
	func setMicMuted(core: Core, call: Call?, muted: Bool) {
		if TelecomManager.callKitEnabled(core: core), let callId = call?.callLog?.callId, let uuid = providerDelegate.uuid(forCallId: callId) {
			requestTransaction(CXTransaction(action: CXSetMutedCallAction(call: uuid, muted: muted)), action: "setMuted")
		} else {
			applyMicMuted(core: core, call: call, muted: muted)
		}
	}

	func applyMicMuted(core: Core, call: Call?, muted: Bool) {
		core.micEnabled = !muted
		call?.microphoneMuted = muted
		DispatchQueue.main.async {
			NotificationCenter.default.post(name: Notification.Name("CallMicMutedChanged"), object: muted)
		}
	}
	
	func startCall(core: Core, addr: String, isSas: Bool = false, isVideo: Bool, isConference: Bool = false) {
		do {
			let address = try Factory.Instance.createAddress(addr: addr)
			try startCallCallKit(core: core, addr: address, isSas: isSas, isVideo: isVideo, isConference: isConference)
		} catch {
			Log.error("[TelecomManager] unable to start outgoing call : \(addr) \(error) ")
			reportOutgoingCallRefused(core: core)
		}
	}
	
	func doCallOrJoinConf(address: Address, isVideo: Bool = false, isConference: Bool = false) {
        CoreContext.shared.doOnCoreQueue { core in
            if let _ = core.findConferenceInformationFromUri(uri: address) {
                do {
                    let meetingAddress = try Factory.Instance.createAddress(addr: address.asStringUriOnly())
                    
                    DispatchQueue.main.async {
                        withAnimation {
                            self.meetingWaitingRoomDisplayed = true
                            self.meetingWaitingRoomSelected = meetingAddress
                        }
                    }
                } catch {}
            } else {
                self.doCallWithCore(
                    addr: address, isVideo: isVideo, isConference: isConference
                )
            }
        }
	}
	
	func doCallWithCore(addr: Address, isVideo: Bool, isConference: Bool) {
		// Ask for the microphone before the call exists (#17). If onboarding's permission step was
		// skipped, the system prompt otherwise appears on top of a CallKit call the user can't
		// easily get back to. Granted or not, the call then goes ahead as it did before.
		if AVAudioSession.sharedInstance().recordPermission == .undetermined {
			Log.info("[TelecomManager] Microphone permission not asked yet, asking before starting the call")
			AVAudioSession.sharedInstance().requestRecordPermission { granted in
				Log.info("[TelecomManager] Microphone permission \(granted ? "granted" : "denied"), starting the call")
				DispatchQueue.main.async {
					PermissionManager.shared.microphonePermissionGranted = granted
				}
				self.doCallWithCore(addr: addr, isVideo: isVideo, isConference: isConference)
			}
			return
		}
		CoreContext.shared.doOnCoreQueue { core in
			do {
				try self.startCallCallKit(core: core, addr: addr, isSas: false, isVideo: isVideo, isConference: isConference)
			} catch {
				Log.error("[TelecomManager] unable to start outgoing call : \(addr) \(error) ")
				self.reportOutgoingCallRefused(core: core)
			}
		}
	}
	
	/// Tells the user an outgoing call never started (#58). Without this, tapping call when the core
	/// refuses the invite (most often: a second call while the first is still ringing) did nothing
	/// visible. Also drops the call screen that startCallCallKit already requested when no other
	/// call is left to show. Must be called on the core queue.
	func reportOutgoingCallRefused(core: Core) {
		let noCallLeft = core.callsNb == 0
		let generation = callStateGeneration.current
		DispatchQueue.main.async {
			ToastViewModel.shared.show("Failed_toast_outgoing_call_refused")
		}
		// Reset all call UI flags (not just callDisplayed) when no call remains, so a generation
		// bump in startCallCallKit can never strand a prior call's callInProgress (#46).
		if noCallLeft {
			resetCallState(expectedGeneration: generation)
		}
	}
	
	private func makeRecordFilePath(address: String) -> String {
		var filePath = "call_recording_sip_" + LinphoneUtils.stripSipScheme(address) + "_on_"
		
		filePath = filePath.appending("\(Int(Date().timeIntervalSince1970)).mkv")
		
		let writablePath = FileUtil.sharedContainerUrl().appendingPathComponent("Library/Recordings/\(filePath)")
		return writablePath.path
	}
	
	func doCall(core: Core, addr: Address, isSas: Bool, isVideo: Bool, isConference: Bool = false, callKitUuid: UUID? = nil) throws {
		// let displayName = FastAddressBook.displayName(for: addr.getCobject)
		
		let lcallParams = try core.createCallParams(call: nil)
		/*
		 if ConfigManager.instance().lpConfigBoolForKey(key: "edge_opt_preference") && AppManager.network() == .network_2g {
		 Log.directLog(BCTBX_LOG_MESSAGE, text: "Enabling low bandwidth mode")
		 lcallParams.lowBandwidthEnabled = true
		 }
		 
		 if (displayName != nil) {
		 try addr.setDisplayname(newValue: displayName!)
		 }
		 
		 if(ConfigManager.instance().lpConfigBoolForKey(key: "override_domain_with_default_one")) {
		 try addr.setDomain(newValue: ConfigManager.instance().lpConfigStringForKey(key: "domain", section: "assistant"))
		 }
		 */
		
		if nextCallIsTransfer {
			let call = core.currentCall
			try call?.transferTo(referTo: addr)
			nextCallIsTransfer = false
		} else {
			// We set the record file name here because we can't do it after the call is started.
			// let writablePath = AppManager.recordingFilePathFromCall(address: addr.username! )
			// Log.directLog(BCTBX_LOG_DEBUG, text: "record file path: \(writablePath)")
			// lcallParams.recordFile = writablePath
			
			lcallParams.recordFile = makeRecordFilePath(address: addr.asStringUriOnly())
			
			if isSas {
				lcallParams.mediaEncryption = .ZRTP
			}
			
			if isConference {
				lcallParams.videoEnabled = true
				lcallParams.videoDirection = isVideo && core.videoPreviewEnabled ? MediaDirection.SendRecv : MediaDirection.RecvOnly
				/*		if (ConferenceWaitingRoomViewModel.sharedModel.joinLayout.value! != .AudioOnly) {
				 lcallParams.videoEnabled = true
				 lcallParams.videoDirection = ConferenceWaitingRoomViewModel.sharedModel.isVideoEnabled.value == true ? .SendRecv : .RecvOnly
				 lcallParams.conferenceVideoLayout = ConferenceWaitingRoomViewModel.sharedModel.joinLayout.value! == .Grid ? .Grid : .ActiveSpeaker
				 } else {
				 lcallParams.videoEnabled = false
				 }*/
			} else {
				if isVideo {
					lcallParams.videoEnabled = true
					lcallParams.videoDirection = MediaDirection.SendRecv
				} else {
					lcallParams.videoEnabled = false
				}
			}
			
			// Returns nil when the core refuses the call (e.g. another call holds the sound
			// resources and cannot be paused). Callers rely on doCall throwing in that case:
			// a CXStartCallAction handler that returns normally will fulfil the action, leaving
			// CallKit with an active call that no Call object backs and nothing can ever end.
			startingCallKitUuid = callKitUuid
			defer { startingCallKitUuid = nil }
			guard let call = core.inviteAddressWithParams(addr: addr, params: lcallParams) else {
				throw CallStartError.inviteRefusedByCore(addr.asStringUriOnly())
			}

			// The LinphoneCallAppData object should be set on call creation with callback
			// - (void)onCall:StateChanged:withMessage:. If not, we are in big trouble and expect it to crash
			// We are NOT responsible for creating the AppData.
			if let data = TelecomManager.getAppData(sCall: call) {
				data.isConference = isConference
				data.videoRequested = lcallParams.videoEnabled
				if data.callKitUuid == nil {
					data.callKitUuid = callKitUuid
				}
				TelecomManager.setAppData(sCall: call, appData: data)
			} else {
				Log.error("New call instantiated but app data was not set. Expect it to crash.")
				/* will be used later to notify user if video was not activated because of the linphone core*/
			}

			markCallBecameActive()
			DispatchQueue.main.async {
				self.outgoingCallStarted = true
				self.callStarted = true
				if self.callInProgress == false {
					withAnimation {
						self.callInProgress = true
						self.callDisplayed = true
					}
				}
			}
		}
	}
	
	func acceptCall(core: Core, call: Call, hasVideo: Bool) {
		do {
			let callParams = try core.createCallParams(call: call)
			callParams.recordFile = makeRecordFilePath(address: call.remoteAddress?.asStringUriOnly() ?? "")
			callParams.videoEnabled = hasVideo
			/*if (ConfigManager.instance().lpConfigBoolForKey(key: "edge_opt_preference")) {
			 let low_bandwidth = (AppManager.network() == .network_2g)
			 if (low_bandwidth) {
			 Log.directLog(BCTBX_LOG_MESSAGE, text: "Low bandwidth mode")
			 }
			 callParams.lowBandwidthEnabled = low_bandwidth
			 }*/
			
			// We set the record file name here because we can't do it after the call is started.
			// let address = call.callLog?.fromAddress
			// let writablePath = AppManager.recordingFilePathFromCall(address: address?.username ?? "")
			// Log.directLog(BCTBX_LOG_MESSAGE, text: "Record file path: \(String(describing: writablePath))")
			// callParams.recordFile = writablePath
			
			/*
			 if let chatView : ChatConversationView = PhoneMainView.instance().VIEW(ChatConversationView.compositeViewDescription()), chatView.isVoiceRecording {
			 Log.directLog(BCTBX_LOG_MESSAGE, text: "Voice recording in progress, stopping it befoce accepting the call.")
			 chatView.stopVoiceRecording()
			 }*/
			
			if call.callLog?.wasConference() == true {
				// Prevent incoming group call to start in audio only layout
				// Do the same as the conference waiting room
				callParams.videoEnabled = true
				callParams.videoDirection = core.videoActivationPolicy?.automaticallyInitiate == true ? .SendRecv : .RecvOnly
				Log.info("[Context] Enabling video on call params to prevent audio-only layout when answering")
			}
			
			try call.acceptWithParams(params: callParams)
			
			// Read on the core queue, not inside the main block (#48)
			let callsCount = core.calls.count
			DispatchQueue.main.async {
				self.callStarted = true
				if self.callDisplayed {
					self.callDisplayed = callsCount <= 1
				}
			}
			
			if callsCount > 1 {
				DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
					self.callDisplayed = true
				}
			}
		} catch {
			Log.error("accept call failed \(error)")
			if core.callsNb == 0 {
				resetCallState(expectedGeneration: callStateGeneration.current)
			}
		}
	}
	
	/// Advances the call-activity generation so any earlier queued teardown from a prior call
	/// (.End/.Error, .Released, reportOutgoingCallRefused) will not wipe UI state for the new call (#46).
	@discardableResult
	func markCallBecameActive() -> UInt64 {
		callStateGeneration.bump()
	}

	// callInProgress gates the scenePhase core start/stop in LinphoneApp, so it must never stay set
	// once no call remains: the core stopped on the last backgrounding would never be restarted.
	// Pass `expectedGeneration` when called from a core-queue teardown check so a newer call answered
	// or started before the main-queue block runs is never cleared; pass `nil` for unconditional
	// resets such as `providerDidReset` (#46).
	func resetCallState(expectedGeneration: UInt64? = nil) {
		if expectedGeneration == nil {
			callStateGeneration.bump()
		}
		DispatchQueue.main.async {
			if let expected = expectedGeneration, !self.callStateGeneration.matches(expected) {
				Log.info("[TelecomManager] skipping stale resetCallState; a newer call became active")
				return
			}
			let hadCallInProgress = self.callInProgress
			guard hadCallInProgress || self.callDisplayed || self.callStarted || self.callConnected || self.outgoingCallStarted else {
				return
			}
			if hadCallInProgress {
				Log.warn("[TelecomManager] no call in progress but callInProgress was set, clearing it")
			}
			withAnimation {
				self.callInProgress = false
				self.callDisplayed = false
				self.callStarted = false
				self.callConnected = false
				self.outgoingCallStarted = false
			}
		}
	}
	
	func terminateCall(call: Call) {
		CoreContext.shared.doOnCoreQueue { _ in
			do {
				try call.terminate()
				Log.info("Call terminated")
			} catch {
				Log.error("Failed to terminate call failed because \(error)")
			}
		}
	}
	
	/// Do not disturb (#22). A VoIP push must still be reported to CallKit, so it is reported and
	/// ended at once; the INVITE that follows is declined with Busy so the PBX moves on. Neither
	/// rings nor shows the call screen.
	private func turnAwayForDoNotDisturb(call: Call, callId: String, action: DoNotDisturbPolicy.IncomingCallAction) {
		let from = call.remoteAddress?.asStringUriOnly() ?? "unknown"
		if !callId.isEmpty {
			doNotDisturbCallIds.insert(callId)
		}
		
		switch action {
		case .reportToCallKitAndEnd:
			Log.info("[TelecomManager] Do not disturb is on: push for call-id [\(callId)] reported to CallKit and ended at once")
			providerDelegate.reportIncomingCallAndEndForDoNotDisturb(uuid: UUID(), callId: callId)
		case .declineBusy:
			Log.info("[TelecomManager] Do not disturb is on: declining incoming call-id [\(callId)] from [\(from)] with Busy")
			// Do not disturb may have been turned on after the push for this call was shown normally.
			if let removed = providerDelegate.forgetCall(callId: callId) {
				providerDelegate.decline(uuid: removed.uuid)
			}
			do {
				try call.decline(reason: .Busy)
			} catch {
				Log.error("[TelecomManager] Do not disturb: failed to decline call-id [\(callId)]: \(error)")
			}
		case .ring:
			break
		}
	}
	
	func displayIncomingCall(call: Call?, handle: String, hasVideo: Bool, callId: String, displayName: String) {
		let uuid = UUID()
		let callInfo = CallInfo.newIncomingCallInfo(callId: callId)
		
		providerDelegate.trackCall(uuid: uuid, info: callInfo)
		providerDelegate.reportIncomingCall(call: call, uuid: uuid, handle: handle, hasVideo: hasVideo, displayName: displayName)
	}
	
	func incomingDisplayName(call: Call, completion: @escaping (String) -> Void) {
		CoreContext.shared.doOnCoreQueue { _ in
			ContactsManager.shared.getFriendWithAddressInCoreQueue(address: call.remoteAddress!) { friendResult in
				if call.remoteAddress != nil {
					if call.callLog?.wasConference() != true {
						if let addressFriend = friendResult {
							completion(addressFriend.name!)
						} else if let remoteAddress = call.remoteAddress {
							if remoteAddress.displayName != nil {
								completion(remoteAddress.displayName!)
							} else if remoteAddress.username != nil {
								completion(remoteAddress.username!)
							} else {
								completion(LinphoneUtils.stripSipScheme(remoteAddress.asStringUriOnly()))
							}
						}
					} else {
						completion(call.callLog?.conferenceInfo?.subject ?? "Error Conference Name")
					}
				} else {
					completion("IncomingDisplayName")
				}
			}
		}
	}
	
	static func isAudioRouteAllowedForCall() -> Bool {
		guard AppServices.corePreferences.onlyAllowEarpieceDuringCall else { return true }
		let output = AVAudioSession.sharedInstance().currentRoute.outputs.first
		Log.info("Current audio route output is \(output?.portType.rawValue ?? "Unknown")")
		guard let portType = output?.portType else { return false }
		return portType == .builtInReceiver
			|| portType == .headphones
			|| portType == .usbAudio
			|| portType == .lineOut
	}

	static func callKitEnabled(core: Core) -> Bool {
#if !targetEnvironment(simulator)
		return core.callkitEnabled
#else
		return false
#endif
	}
	
	func requestTransaction(_ transaction: CXTransaction, action: String, completion: ((Error?) -> Void)? = nil) {
		callController.request(transaction) { error in
			if let error = error {
				Log.error("CallKit: Requested transaction \(action) failed because: \(error)")
			} else {
				Log.info("CallKit: Requested transaction \(action) successfully")
			}
			completion?(error)
		}
	}
	
	func onAccountRegistrationStateChanged(core: Core, account: Account, state: RegistrationState, message: String) {
		if core.accountList.count == 1 && (state == .Failed || state == .Cleared) {
			// terminate callkit immediately when registration failed or cleared, supporting single account configuration
			for entry in providerDelegate.snapshotCallEntries() {
				if !entry.callId.isEmpty,
				   let coreCall = core.getCallByCallid(callId: entry.callId),
				   coreCall.state != .PushIncomingReceived {
					// sometimes (for example) due to network, registration failed, in this case, keep the call
					continue
				}
				// Drop the mirror entry before ending the CallKit call so a late CXAnswerCallAction
				// sees nil and fails cleanly instead of latching callInProgress (#44).
				providerDelegate.forgetCall(uuid: entry.uuid)
				providerDelegate.endCall(uuid: entry.uuid)
			}
			endCallkit = true
		} else {
			endCallkit = false
		}
	}
	
	func updateRemoteConfVideo(remConfVideoEnabled: Bool) {
		if self.remoteConfVideo != remConfVideoEnabled {
			DispatchQueue.main.async {
				self.remoteConfVideo.toggle()
				Log.info("[Call] Remote video is \(remConfVideoEnabled ? "activated" : "not activated")")
			}
		}
	}
	
	func onCallStateChanged(core: Core, call: Call, state cstate: Call.State, message: String) {
		let callLog = call.callLog
		let callId = callLog?.callId ?? ""
		
		// Do not disturb (#22): turn the call away before anything rings or is displayed.
		if cstate == .PushIncomingReceived || cstate == .IncomingReceived {
			let action = DoNotDisturbPolicy.incomingCallAction(doNotDisturb: AppServices.corePreferences.doNotDisturb, state: cstate)
			if action != .ring {
				turnAwayForDoNotDisturb(call: call, callId: callId, action: action)
				return
			}
			doNotDisturbCallIds.remove(callId)
		}
		// A call turned away for Do not disturb was never shown, so its end must not touch other calls.
		if doNotDisturbCallIds.contains(callId) {
			if cstate == .Released {
				doNotDisturbCallIds.remove(callId)
				TelecomManager.setAppData(sCall: call, appData: nil)
			}
			return
		}

		if !callInProgress && participantsInvited {
			if let remoteAddress = call.remoteAddress {
				let uuid = UUID()
				let name = remoteAddress.asStringUriOnly()
				let handle = ProviderDelegate.callKitHandle(for: remoteAddress.asStringUriOnly())
				let startCallAction = CXStartCallAction(call: uuid, handle: handle)
				let transaction = CXTransaction(action: startCallAction)
				
				let callInfo = CallInfo.newOutgoingCallInfo(addr: remoteAddress, isSas: false, displayName: name, isVideo: true, isConference: true, callId: callId)
				providerDelegate.trackCall(uuid: uuid, info: callInfo)
				let startGen = markCallBecameActive()
				
				setHeldOtherCalls(core: core, exceptCallid: callId)
				requestTransaction(transaction, action: "startCall") { error in
					guard error != nil else { return }
					self.providerDelegate.forgetCall(uuid: uuid)
					CoreContext.shared.doOnCoreQueue { core in
						if core.callsNb == 0 {
							self.resetCallState(expectedGeneration: startGen)
						}
					}
				}
				DispatchQueue.main.async {
					self.participantsInvited = false
					withAnimation {
						self.callDisplayed = true
					}
				}
			}
		}
		
		if cstate == .PushIncomingReceived {
			Log.info("PushIncomingReceived in core delegate, display callkit call")
			TelecomManager.shared.displayIncomingCall(call: call, handle: "Calling", hasVideo: false, callId: callId, displayName: "Calling")
		} else {
			// let oldRemoteConfVideo = self.remoteConfVideo
			
			if call.conference != nil {
				if call.conference!.activeSpeakerParticipantDevice != nil {
					let direction = call.conference?.activeSpeakerParticipantDevice!.getStreamCapability(streamType: StreamType.Video)
					updateRemoteConfVideo(remConfVideoEnabled: direction == .SendRecv || direction == .SendOnly)
				} else if call.conference!.participantList.first != nil && call.conference!.participantDeviceList.first != nil
							&& call.conference!.participantList.first?.address != nil
							&& call.conference!.participantList.first!.address!.clone()!.equal(address2: (call.conference!.me?.address)!) {
					let direction = call.conference!.participantDeviceList.first!.getStreamCapability(streamType: StreamType.Video)
					updateRemoteConfVideo(remConfVideoEnabled: direction == .SendRecv || direction == .SendOnly)
				} else if call.conference!.participantList.last != nil && call.conference!.participantDeviceList.last != nil
							&& call.conference!.participantList.last?.address != nil {
					let direction = call.conference!.participantDeviceList.last!.getStreamCapability(streamType: StreamType.Video)
					updateRemoteConfVideo(remConfVideoEnabled: direction == .SendRecv || direction == .SendOnly)
				} else {
					updateRemoteConfVideo(remConfVideoEnabled: false)
				}
			} else {
				var remConfVideoEnabled = false
				if call.currentParams != nil {
					// Parenthesised: `a && b || c` made any RecvOnly direction count as video even with
					// video disabled (android #30)
					remConfVideoEnabled = core.videoEnabled && call.currentParams!.videoEnabled
						&& (call.currentParams!.videoDirection == .SendRecv || call.currentParams!.videoDirection == .RecvOnly)
				}
				updateRemoteConfVideo(remConfVideoEnabled: remConfVideoEnabled)
			}
						
			if self.remoteConfVideo {
				Log.info("[Call] Remote video is activated")
			}
			
			let isRecordingByRemoteTmp = call.remoteParams?.isRecording ?? false
			
			let displayName: String
			let friend = ContactsManager.shared.getFriendWithAddress(address: call.remoteAddress)
			
			if let name = friend?.address?.displayName {
				displayName = name
			} else if let name = call.remoteAddress?.displayName {
				displayName = name
			} else if let username = call.remoteAddress?.username {
				displayName = username
			} else if let uri = call.remoteAddress?.asStringUriOnly() {
				displayName = LinphoneUtils.stripSipScheme(uri)
			} else {
				displayName = "Unknown"
			}
			
			DispatchQueue.main.async {
				self.isRecordingByRemote = isRecordingByRemoteTmp
				
				if isRecordingByRemoteTmp {
					ToastViewModel.shared.show("\(displayName) is recording")
				} else if let toast = ToastViewModel.shared.toast,
						  toast.message.contains("is recording") {
					ToastViewModel.shared.hide()
				}
			}
			
			if isRecordingByRemoteTmp {
				Log.info("[Call] Call is recording by \(call.remoteAddress?.asStringUriOnly() ?? "")")
			} else {
				Log.info("[Call] Recording is stopped by \(call.remoteAddress?.asStringUriOnly() ?? "")")
			}
			
			if cstate == Call.State.PausedByRemote {
				DispatchQueue.main.async {
					self.isPausedByRemote = true
				}
			} else {
				DispatchQueue.main.async {
					self.isPausedByRemote = false
				}
			}
			
			if cstate == Call.State.Connected {
				DispatchQueue.main.async {
					self.callConnected = true
					self.meetingWaitingRoomSelected = nil
					self.meetingWaitingRoomDisplayed = false
				}
			}
			
			if call.userData == nil {
				let appData = CallAppData()
				if call.dir == .Outgoing {
					appData.callKitUuid = startingCallKitUuid
				}
				TelecomManager.setAppData(sCall: call, appData: appData)
			} else if call.dir == .Outgoing, let appData = TelecomManager.getAppData(sCall: call), appData.callKitUuid == nil, let pendingUuid = startingCallKitUuid {
				appData.callKitUuid = pendingUuid
			}
			
			switch cstate {
			case .IncomingReceived:
				let addr = call.remoteAddress
				incomingDisplayName(call: call) { displayNameResult in
					let displayName = displayNameResult
	#if targetEnvironment(simulator)
					self.markCallBecameActive()
					DispatchQueue.main.async {
						self.outgoingCallStarted = false
						self.callStarted = false
						if self.callInProgress == false {
							withAnimation {
								self.callInProgress = true
								self.callDisplayed = true
							}
						}
					}
	#endif
					if TelecomManager.callKitEnabled(core: core) {
						let uuid = self.providerDelegate.uuid(forCallId: callId)
						TelecomManager.uuidReplacedCall = callId
						
						if uuid != nil {
							// Tha app is now registered, updated the call already existed.
							self.providerDelegate.updateCall(uuid: uuid!, handle: addr!.asStringUriOnly(), hasVideo: self.remoteConfVideo, displayName: displayName)
						} else {
							// An offer with a video stream (e.g. a ring group whose SIP profile adds one) isn't a
							// video call when this device can't do video at all (android #30)
							let videoEnabled = core.videoEnabled && (call.remoteParams?.videoEnabled ?? false)
							let isConference = call.callLog?.wasConference() ?? false
							let videoDir = call.remoteParams?.videoDirection != MediaDirection.Inactive
							self.displayIncomingCall(call: call, handle: addr!.asStringUriOnly(), hasVideo: videoEnabled && videoDir && !isConference, callId: callId, displayName: displayName)
						}
					}
				}
			case .StreamsRunning:
				if TelecomManager.callKitEnabled(core: core) {
					
					DispatchQueue.main.async {
						self.outgoingCallStarted = false
					}
					
					if let uuid = providerDelegate.uuid(forCallId: callId) {
						if providerDelegate.markOutgoingConnected(uuid: uuid) {
							Log.info("CallKit: outgoing call connected with uuid \(uuid) and callId \(callId)")
							providerDelegate.reportOutgoingCallConnected(uuid: uuid)
						}

						if call.microphoneMuted || !core.micEnabled {
							applyMicMuted(core: core, call: call, muted: true)
							requestTransaction(CXTransaction(action: CXSetMutedCallAction(call: uuid, muted: true)), action: "setMuted")
						}
					}
				}
				
				actionToFulFill?.fulfill()
				actionToFulFill = nil
			case .Paused:
				actionToFulFill?.fulfill()
				actionToFulFill = nil
			case .OutgoingInit,
					.OutgoingProgress,
					.OutgoingRinging,
					.OutgoingEarlyMedia:
				
				if TelecomManager.callKitEnabled(core: core) {
					let preferredUuid = TelecomManager.getAppData(sCall: call)?.callKitUuid
					switch providerDelegate.resolveOutgoingCall(callId: callId, preferredUuid: preferredUuid) {
					case let .startedConnecting(uuid, _):
						Log.info("CallKit: outgoing call started connecting with uuid \(uuid) and callId \(callId)")
						providerDelegate.reportOutgoingCallStartedConnecting(uuid: uuid)
					case .alreadyBound:
						break
					case .untracked:
						if !callId.isEmpty {
							referedToCall = callId
						}
					}
				}
			case .End,
					.Error:
				
				UIDevice.current.isProximityMonitoringEnabled = false
				if core.callsNb == 0 {
					core.outputAudioDevice = core.defaultOutputAudioDevice
				}
				
				// if core.callsNb == 0 {
				self.incomingDisplayName(call: call) { displayNameResult in
					var displayName = "Unknown"
					if call.dir == .Incoming {
						displayName = displayNameResult
					} else { // if let addr = call.remoteAddress, let contactName = FastAddressBook.displayName(for: addr.getCobject) {
						displayName = "TODOContactName"
					}
					// Still on the core queue here (#48): read and drive the core now, publish on main below
					let noCallsLeft = core.callsNb == 0
					let generation = self.callStateGeneration.current
					var resumedRemainingCall = false
					if noCallsLeft {
						do {
							try core.setVideodevice(newValue: "AV Capture: com.apple.avfoundation.avcapturedevice.built-in_video:1")
						} catch _ {

						}
					} else if let lastCall = core.calls.last {
						self.setHeld(call: lastCall, hold: false)
						resumedRemainingCall = true
					}
					let callLogStatus = callLog?.status
					let notifyMissedCall = callLog == nil || callLogStatus == .Missed || callLogStatus == .Aborted || callLogStatus == .EarlyAborted

					DispatchQueue.main.async {
						if noCallsLeft && self.callStateGeneration.matches(generation) {
							UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["linphone-earpiece-enforcement"])
							UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ["linphone-earpiece-enforcement"])

							withAnimation {
								self.outgoingCallStarted = false
								self.callInProgress = false
								self.callDisplayed = false
								self.callStarted = false
								self.callConnected = false
							}
						} else if resumedRemainingCall {
							DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
								self.remainingCall = true
								DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
									self.remainingCall = false
								}
							}
						}
						
						if UIApplication.shared.applicationState != .active && notifyMissedCall {
							// Configure the notification's payload.
							let content = UNMutableNotificationContent()
							content.title = NSString.localizedUserNotificationString(forKey: NSLocalizedString("notification_missed_call_title", comment: ""), arguments: nil)
							content.body = NSString.localizedUserNotificationString(forKey: displayName, arguments: nil)
							
							// Deliver the notification.
							let request = UNNotificationRequest(identifier: "call_request", content: content, trigger: nil) // Schedule the notification.
							let center = UNUserNotificationCenter.current()
							center.add(request) { (error: Error?) in
								if error != nil {
									Log.info("Error while adding notification request : \(error!.localizedDescription)")
								}
							}
						}
					}
				}
				// }
				
				if TelecomManager.callKitEnabled(core: core) {
					var uuid = providerDelegate.uuid(forCallId: callId)
					if callId == referedToCall {
						// refered call ended before connecting
						Log.info("Callkit: end refered to call: \(String(describing: referedToCall))")
						referedFromCall = nil
						referedToCall = nil
					}
					if uuid == nil && call.dir == .Outgoing && callId.isEmpty {
						// Outgoing call ended before its call-id was bound
						let preferredUuid = TelecomManager.getAppData(sCall: call)?.callKitUuid
						uuid = providerDelegate.pendingOutgoingUuid(preferredUuid: preferredUuid)
					}
					if let uuid = uuid {
						if callId == referedFromCall {
							Log.info("Callkit: end refered from call: \(String(describing: referedFromCall))")
							referedFromCall = nil
							let nextCallId = referedToCall ?? ""
							referedToCall = nil
							_ = providerDelegate.rekeyCall(uuid: uuid, to: nextCallId)
							break
						}
						if endCallKitReplacedCall {
							let transaction = CXTransaction(action: CXEndCallAction(call: uuid))
							requestTransaction(transaction, action: "endCall")
						} else {
							endCallKitReplacedCall = true
						}
						
					}
				}
			case .Released:
				TelecomManager.setAppData(sCall: call, appData: nil)
				if core.callsNb == 0 {
					let generation = callStateGeneration.current
					UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["linphone-earpiece-enforcement"])
					UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ["linphone-earpiece-enforcement"])
					resetCallState(expectedGeneration: generation)
				}
			case .Referred:
				referedFromCall = call.callLog?.callId
			default:
				break
			}
		}
		// post Notification kLinphoneCallUpdate
		NotificationCenter.default.post(name: Notification.Name("LinphoneCallUpdate"), object: self, userInfo: [
			AnyHashable("call"): NSValue.init(pointer: UnsafeRawPointer(call.getCobject)),
			AnyHashable("state"): NSNumber(value: cstate.rawValue),
			AnyHashable("message"): message
		])
	}
}

// swiftlint:enable type_body_length
// swiftlint:enable cyclomatic_complexity
// swiftlint:enable line_length
