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

import Foundation
import linphonesw

class LinphoneUtils: NSObject {
	static let RECORDING_FILE_NAME_HEADER = "call_recording_sip_"
	static let RECORDING_FILE_NAME_URI_TIMESTAMP_SEPARATOR = "_on_"
	static let RECORDING_MKV_FILE_EXTENSION = ".mkv"
	static let RECORDING_SMFF_FILE_EXTENSION = ".smff"
	
	public class func isChatRoomAGroup(chatRoom: ChatRoom) -> Bool {
		let oneToOne = chatRoom.hasCapability(mask: ChatRoom.Capabilities.OneToOne.rawValue)
		let conference = chatRoom.hasCapability(mask: ChatRoom.Capabilities.Conference.rawValue)
		return !oneToOne && conference
	}
	
	public class func getChatIconState(chatState: Int) -> String {
		return switch chatState {
		case ChatMessage.State.Displayed.rawValue, ChatMessage.State.FileTransferDone.rawValue:
			"checks"
		case ChatMessage.State.DeliveredToUser.rawValue:
			"check"
		case ChatMessage.State.Delivered.rawValue:
			"envelope-simple"
		case ChatMessage.State.NotDelivered.rawValue, ChatMessage.State.FileTransferError.rawValue:
			"warning-circle"
		case ChatMessage.State.InProgress.rawValue, ChatMessage.State.FileTransferInProgress.rawValue:
			"animated-in-progress"
		default:
			"animated-in-progress"
		}
	}
	
	public class func getChatRoomId(room: ChatRoom) -> String {
		return room.identifier ?? ""
		//return getChatRoomId(localAddress: room.localAddress!, remoteAddress: room.peerAddress!)
	}
	
	public class func getChatRoomId(localAddress: Address, remoteAddress: Address) -> String {
		let localSipUri = localAddress.clone()
		localSipUri!.clean()
		let remoteSipUri = remoteAddress.clone()
		remoteSipUri!.clean()
		return getChatRoomId(localSipUri: localSipUri!.asStringUriOnly(), remoteSipUri: remoteSipUri!.asStringUriOnly())
	}
	
	public class func getChatRoomId(localSipUri: String, remoteSipUri: String) -> String {
		return "\(localSipUri)#~#\(remoteSipUri)"
	}
	
	public class func applyInternationalPrefix(core: Core, account: Account? = nil) -> Bool {
		return	account?.params?.useInternationalPrefixForCallsAndChats == true 
		|| core.defaultAccount?.params?.useInternationalPrefixForCallsAndChats == true
	}
	
	/// Turns a typed vanity number such as "1-800-FLOWERS" into digits with the standard
	/// keypad letter mapping (#34). Returns nil for anything that doesn't look like a number with
	/// letters in it (SIP usernames, addresses, plain digits), so callers can use it as is.
	public class func vanityNumberToDigits(_ input: String) -> String? {
		let trimmed = input.trimmingCharacters(in: .whitespaces)
		guard let first = trimmed.first, first.isASCII, first.isNumber || first == "+" else { return nil }
		let keypad: [Character: Character] = [
			"A": "2", "B": "2", "C": "2", "D": "3", "E": "3", "F": "3",
			"G": "4", "H": "4", "I": "4", "J": "5", "K": "5", "L": "5",
			"M": "6", "N": "6", "O": "6", "P": "7", "Q": "7", "R": "7", "S": "7",
			"T": "8", "U": "8", "V": "8", "W": "9", "X": "9", "Y": "9", "Z": "9"
		]
		var digits = ""
		var hasLetter = false
		for char in trimmed {
			if char.isASCII && (char.isNumber || char == "+" || char == "*" || char == "#") {
				digits.append(char)
			} else if char.isASCII, let digit = keypad[Character(char.uppercased())] {
				digits.append(digit)
				hasLetter = true
			} else if char == " " || char == "-" || char == "." || char == "(" || char == ")" {
				continue
			} else {
				return nil
			}
		}
		return hasLetter ? digits : nil
	}
	
	public class func isEndToEndEncryptedChatAvailable(core: Core) -> Bool {
		return core.limeX3DhEnabled &&
		core.defaultAccount?.params?.limeServerUrl != nil &&
		core.defaultAccount?.params?.conferenceFactoryUri != nil
	}
	
	public class func createConferenceScheduler(core: Core) -> ConferenceScheduler? {
		let account = LinphoneUtils.getDefaultAccount()
		if let url = account?.params?.ccmpServerUrl, !url.isEmpty {
			Log.info(
				"CCMP server URL has been set in Account's params, using CCMP conference scheduler"
			)
			
			let conferenceScheduler = try? core.createConferenceSchedulerWithType(
				account: account,
				schedulingType: .CCMP
			)
				
			return conferenceScheduler
		}
		Log.info(
			"CCMP server URL hasn't been set in Account's params, using SIP conference scheduler"
		)
		
		let conferenceScheduler = try? core.createConferenceSchedulerWithType(
			account: account,
			schedulingType: .SIP
		)
		
		return conferenceScheduler
	}
	
	public class func getChatRoomParamsForMeetingInvitationsAndUpdates(core: Core) -> ConferenceParams? {
		if let chatRoomParams = try? core.createConferenceParams(conference: nil) {
			chatRoomParams.chatEnabled = true
			chatRoomParams.groupEnabled = false
			chatRoomParams.subject = "Meeting invitation" // Won't be used

			if let chatParams = chatRoomParams.chatParams {
				chatParams.ephemeralLifetime = 0 // Make sure ephemeral messages are disabled by default

				if isEndToEndEncryptedChatAvailable(core: core) {
					Log.info("\(#function) LIME is available, sending invitation through 1-1 E2E-encrypted chat rooms with each participant")

					chatParams.backend = ChatRoom.Backend.FlexisipChat
					chatRoomParams.securityLevel = Conference.SecurityLevel.EndToEnd
				} else {
					Log.warn("\(#function) LIME is not available, sending invitation through 1-1 clear-text chat rooms with each participant")

					chatParams.backend = ChatRoom.Backend.Basic
					chatRoomParams.securityLevel = Conference.SecurityLevel.None
				}
			}

			return chatRoomParams
		}

		return nil
	}

	public class func getChatRoomParamsForOneToOneConversationWithAddress(address: Address, conference: Conference? = nil) -> ConferenceParams? {
		guard let core = CoreContext.shared.mCore, let account = getDefaultAccount(), let accountParams = account.params else { return nil }

		guard let params = try? core.createConferenceParams(conference: conference) else { return nil }
		params.chatEnabled = true
		params.groupEnabled = false
		params.subject = NSLocalizedString("conversation_one_to_one_hidden_subject", comment: "")
		params.account = account

		guard let chatParams = params.chatParams else { return nil }
		chatParams.ephemeralLifetime = 0 // Make sure ephemeral is disabled by default

		let sameDomain = address.domain == AppServices.corePreferences.defaultDomain && address.domain == accountParams.domain
		if accountParams.instantMessagingEncryptionMandatory && sameDomain {
			Log.info("\(#function) Account is in secure mode & domain matches, requesting E2E encryption")
			chatParams.backend = ChatRoom.Backend.FlexisipChat
			params.securityLevel = Conference.SecurityLevel.EndToEnd
		} else if !accountParams.instantMessagingEncryptionMandatory {
			if isEndToEndEncryptedChatAvailable(core: core) {
				Log.info("\(#function) Account is in interop mode but LIME is available, requesting E2E encryption")
				chatParams.backend = ChatRoom.Backend.FlexisipChat
				params.securityLevel = Conference.SecurityLevel.EndToEnd
			} else if isGroupChatAvailable(core: core) {
				Log.info("\(#function) Account is in interop mode but LIME isn't available, creating a Flexisip chat room without end-to-end encryption")
				chatParams.backend = ChatRoom.Backend.FlexisipChat
				params.securityLevel = Conference.SecurityLevel.None
			} else {
				Log.info("\(#function) Account is in interop mode but LIME isn't available, creating a SIP simple conversation")
				chatParams.backend = ChatRoom.Backend.Basic
				params.securityLevel = Conference.SecurityLevel.None
			}
		} else {
			return nil
		}
		return params
	}

	public class func createGroupCall(core: Core, account: Account?, subject: String) -> Conference? {
		do {
			let conferenceParams = try core.createConferenceParams(conference: nil)
			conferenceParams.videoEnabled = true
			conferenceParams.account = account
			conferenceParams.subject = subject
			
			// Enable end-to-end encryption if client supports it
			//if isEndToEndEncryptedChatAvailable(core: core) {
			if false {
				Log.info("\(#function) Requesting EndToEnd security level for conference")
				conferenceParams.securityLevel = .EndToEnd
			} else {
				Log.info("\(#function) Requesting PointToPoint security level for conference")
				conferenceParams.securityLevel = .PointToPoint
			}
			
			// Allows to have a chat room within the conference
			conferenceParams.chatEnabled = true
			
			Log.info("\(#function) Creating group call with subject \(conferenceParams.subject ?? "Unknown")")
			
			let confWithParams = try core.createConferenceWithParams(params: conferenceParams)
			
			return confWithParams
		} catch let error {
			Log.info("\(#function) Error while creating group call: \(error)")
			return nil
		}
	}
	
	public class func getConversationId(chatRoom: ChatRoom) -> String {
		return chatRoom.identifier ?? ""
		
	}
	
	public class func getDefaultAccount() -> Account? {
		return CoreContext.shared.mCore.defaultAccount ?? (CoreContext.shared.mCore.accountList.first ?? nil)
	}

	public class func getAddressAsCleanStringUriOnly(address: Address) -> String {
		guard let cleaned = address.clone() else {
			return address.asStringUriOnly()
		}
		cleaned.clean()
		return cleaned.asStringUriOnly()
	}

	/// The phone number in a SIP address field entry, or nil. "4253338358", "sip:+1 425-333-8358@domain"
	/// and "(425) 333.8358@domain" all qualify: the part before "@" (scheme removed) must be digits with
	/// an optional leading "+", ignoring spaces, dashes, dots and parentheses (android #36).
	public class func phoneNumberFromSipEntry(_ entry: String) -> String? {
		var value = entry.trimmingCharacters(in: .whitespacesAndNewlines)
		for scheme in ["sips:", "sip:"] where value.lowercased().hasPrefix(scheme) {
			value = String(value.dropFirst(scheme.count))
			break
		}
		if let at = value.firstIndex(of: "@") {
			value = String(value[..<at])
		}
		let separators: Set<Character> = [" ", "-", ".", "(", ")"]
		value = String(value.filter { !separators.contains($0) })
		let digits = value.hasPrefix("+") ? String(value.dropFirst()) : value
		guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else {
			return nil
		}
		return value
	}

	/// The spellings a North American number may be stored or received under: +14253338358,
	/// 14253338358 (how AN delivers texts) and 4253338358. Excludes `number` itself; empty for
	/// anything that isn't a 10-digit, or 11-digit starting with 1, number (android #36).
	public class func nanpPhoneNumberVariants(_ number: String) -> [String] {
		guard let cleaned = phoneNumberFromSipEntry(number), !cleaned.contains("@") else { return [] }
		let digits = cleaned.hasPrefix("+") ? String(cleaned.dropFirst()) : cleaned
		let national: String
		if digits.count == 10 && !cleaned.hasPrefix("+") {
			national = digits
		} else if digits.count == 11 && digits.hasPrefix("1") {
			national = String(digits.dropFirst())
		} else {
			return []
		}
		return ["+1" + national, "1" + national, national].filter { $0 != number }
	}

	/// True when two phone numbers are the same once separators are ignored, including the NANP
	/// +1 / 1 / national spellings.
	public class func phoneNumbersMatch(_ first: String, _ second: String) -> Bool {
		guard let lhs = phoneNumberFromSipEntry(first), let rhs = phoneNumberFromSipEntry(second) else {
			return false
		}
		return lhs == rhs || nanpPhoneNumberVariants(lhs).contains(rhs)
	}

	/// Moves SIP address field entries that are really phone numbers to the phone numbers, skipping
	/// numbers the contact already has (android #36). Other entries and their order are kept.
	public class func movePhoneNumbersOutOfSipEntries(sipAddresses: [String], phoneNumbers: [String]) -> (sipAddresses: [String], phoneNumbers: [String]) {
		var keptSipAddresses: [String] = []
		var allPhoneNumbers = phoneNumbers
		for entry in sipAddresses {
			guard !entry.isEmpty, let number = phoneNumberFromSipEntry(entry) else {
				keptSipAddresses.append(entry)
				continue
			}
			if !allPhoneNumbers.contains(where: { phoneNumbersMatch($0, number) }) {
				allPhoneNumbers.append(number)
			}
		}
		return (keptSipAddresses, allPhoneNumbers)
	}

	public class func getDisplayAddress(address: Address) -> String {
		let username = address.username ?? ""
		if AppServices.corePreferences.hideSipAddresses && !username.isEmpty {
			// AN: never show a full SIP URI when they are hidden, only the number/extension (android #25)
			return username
		}
		if !AppServices.corePreferences.onlyDisplaySipUriUsername || username.isEmpty {
			return getAddressAsCleanStringUriOnly(address: address)
		}
		let homeDomain = getDefaultAccount()?.params?.domain
		if address.domain == homeDomain || address.domain == AppServices.corePreferences.defaultDomain {
			return username
		}
		return getAddressAsCleanStringUriOnly(address: address)
	}

	public class func getAccountForAddress(address: Address) -> Account? {
		return CoreContext.shared.mCore.accountList.first { $0.params?.identityAddress?.weakEqual(address2: address) == true }
	}
	
	public class func isRemoteConferencingAvailable(core: Core) -> Bool {
		return core.defaultAccount?.params?.audioVideoConferenceFactoryAddress != nil
	}
	
	public class func isGroupChatAvailable(core: Core) -> Bool {
		return core.defaultAccount?.params?.conferenceFactoryUri != nil
	}
	
	public class func isCallLogMissed(callLog: CallLog) -> Bool {
		return callLog.dir == .Incoming && (callLog.status == .Missed || callLog.status == .Aborted || callLog.status == .EarlyAborted)
	}
	
	public class func jwtTokenToJson(token: String) -> [String: Any]? {
		let parts = token.components(separatedBy: ".")
		guard parts.count >= 2 else {
			return nil
		}
		
		var payload = parts[1]
			.replacingOccurrences(of: "-", with: "+")
			.replacingOccurrences(of: "_", with: "/")
		let padding = (4 - payload.count % 4) % 4
		if padding > 0 {
			payload += String(repeating: "=", count: padding)
		}
		
		guard let data = Data(base64Encoded: payload),
			  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
			return nil
		}
		return json
	}
}

/// The decisions behind Do not disturb (#22), kept apart from CallKit, the core and the
/// notification center so they can be unit tested.
enum DoNotDisturbPolicy {
	enum IncomingCallAction: Equatable {
		/// Handle the call as usual.
		case ring
		/// A VoIP push arrived but the INVITE has not yet. PushKit requires every VoIP push to be
		/// reported to CallKit, so report the call and end it at once as unanswered.
		case reportToCallKitAndEnd
		/// The INVITE arrived: decline it with 486 Busy so the PBX moves on (voicemail, next device).
		case declineBusy
	}
	
	static func incomingCallAction(doNotDisturb: Bool, state: Call.State) -> IncomingCallAction {
		guard doNotDisturb else { return .ring }
		switch state {
		case .PushIncomingReceived:
			return .reportToCallKitAndEnd
		case .IncomingReceived:
			return .declineBusy
		default:
			return .ring
		}
	}
	
	/// Message notifications still arrive while Do not disturb is on, but silently.
	static func playsMessageSound(doNotDisturb: Bool) -> Bool {
		return !doNotDisturb
	}
}
