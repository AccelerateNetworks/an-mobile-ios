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
import PhoneNumberKit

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
		case ChatMessage.State.Displayed.rawValue:
			"checks"
		case ChatMessage.State.DeliveredToUser.rawValue:
			"check"
		case ChatMessage.State.Delivered.rawValue:
			"envelope-simple"
		case ChatMessage.State.NotDelivered.rawValue, ChatMessage.State.FileTransferError.rawValue:
			"warning-circle"
		// still on its way (an uploaded file is not yet a delivered message); there is no "animated-in-progress"
		// picture, so these showed nothing
		case ChatMessage.State.InProgress.rawValue, ChatMessage.State.FileTransferInProgress.rawValue,
			ChatMessage.State.FileTransferDone.rawValue:
			"clock"
		default:
			"clock"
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

	private static let phoneNumberUtility = PhoneNumberUtility()

	/// Parses `number` in the account's country with libphonenumber's rules. Returns nil when the
	/// number isn't valid there, instead of trimming it to fit as liblinphone's dial plan does.
	public class func getE164(number: String, account: Account) -> String? {
		guard let parsed = try? phoneNumberUtility.parse(number, withRegion: getCountryIso(account: account), ignoreType: false) else {
			return nil
		}
		return phoneNumberUtility.format(parsed, toType: .e164)
	}

	private class func getCountryIso(account: Account) -> String {
		if let iso = account.params?.internationalPrefixIsoCountryCode, iso.count == 2 {
			return iso
		}
		let prefix = account.params?.internationalPrefix ?? ""
		if prefix.isEmpty || prefix == "1" {
			return "US"
		}
		return Factory.Instance.dialPlans.first(where: { $0.countryCallingCode == prefix })?.isoCountryCode ?? "US"
	}

	/// Use instead of Core.interpretUrl for typed and contact input. When liblinphone applies the
	/// international prefix it keeps only the last national-length digits, so a mistyped
	/// 42533383589 would become +12533383589. Here a valid number becomes E.164 and anything else
	/// is kept as typed. A NANP vanity number (see vanityNumberToDigits) becomes its keypad digits
	/// when those form a valid number for the account's country. Must be called on the core queue.
	public class func interpretUrl(core: Core, url: String, account: Account? = nil) -> Address? {
		if let vanityDigits = vanityNumberToDigits(url),
		   let vanityAccount = account ?? getDefaultAccount(),
		   getE164(number: vanityDigits, account: vanityAccount) != nil {
			return interpretUrl(core: core, url: vanityDigits, account: account)
		}
		let applyPrefix = applyInternationalPrefix(core: core, account: account)
		guard applyPrefix, let account = account ?? getDefaultAccount(), account.isPhoneNumber(username: url) else {
			return core.interpretUrl(url: url, applyInternationalPrefix: applyPrefix)
		}
		guard let e164 = getE164(number: url, account: account) else {
			return core.interpretUrl(url: url, applyInternationalPrefix: false)
		}
		guard let address = account.params?.identityAddress?.clone(),
			  (try? address.setUsername(newValue: e164)) != nil,
			  (try? address.setDisplayname(newValue: nil)) != nil else {
			return core.interpretUrl(url: e164, applyInternationalPrefix: false)
		}
		address.clean()
		return address
	}

	/// AN's messaging service delivers inbound texts from, and keys server-side threads on, a
	/// +1 number's E.164 form without the plus (14253338358), under the scheme in
	/// [app] chat_peer_scheme ("sip", the default, or "sips") whatever the account's identity uses;
	/// it must match the server's, as liblinphone treats sip: and sips: peers as different
	/// conversations. Other countries' numbers are returned unchanged. A 1-on-1 conversation must
	/// be both searched for and created with the address returned here, or it splits from its
	/// inbound half.
	/// Without the international prefix setting, a US/NANP number still takes the PBX's form (pbxNumberAddress).
	/// Must be called on the core queue.
	public class func getChatPeerAddress(address: Address, account: Account? = nil, quiet: Bool = false) -> Address {
		guard let account = account ?? getDefaultAccount(),
			  account.params?.useInternationalPrefixForCallsAndChats == true,
			  let username = address.username,
			  address.domain?.caseInsensitiveCompare(account.params?.domain ?? "") == .orderedSame,
			  account.isPhoneNumber(username: username) else {
			return pbxNumberAddress(address: address, account: account)
		}
		guard let e164 = getE164(number: username, account: account) else {
			if !quiet {
				Log.info("\(#function) [\(username)] isn't a valid number for the account's country, using it as typed for chat peer [\(address.asStringUriOnly())]")
			}
			return pbxNumberAddress(address: address, account: account)
		}
		guard e164.hasPrefix("+1"),
			  let peer = address.clone(),
			  (try? peer.setUsername(newValue: String(e164.dropFirst()))) != nil else {
			return address
		}
		peer.secure = isChatPeerSecure()
		if !quiet {
			Log.info("\(#function) Using [\(peer.asStringUriOnly())] as chat peer for [\(address.asStringUriOnly())]")
		}
		return peer
	}

	/// The PBX's form of a number picked or typed for a call, a conversation or a group member. A US/NANP number
	/// on the account's domain (+1 206 209 8768, 1-206-209-8768, (206) 209-8768, 2062098768) becomes its 11 digits
	/// without the plus (12062098768), the form the PBX and the group bridge register. The scheme, the domain, the
	/// display name and anything else (extensions, SIP names, other countries' numbers) are kept as they are.
	/// Same rules as WireNumberCanonicalizer (and Android's). Core queue only.
	public class func pbxNumberAddress(address: Address, account: Account? = nil) -> Address {
		guard let account = account ?? getDefaultAccount(),
			  let username = address.username,
			  address.domain?.caseInsensitiveCompare(account.params?.domain ?? "") == .orderedSame else {
			return address
		}
		let wire = WireNumberCanonicalizer.canonicalWire(username)
		guard wire != username, wire.count == 11, wire.hasPrefix("1"), wire.allSatisfy({ $0.isASCII && $0.isNumber }),
			  let normalized = address.clone(),
			  (try? normalized.setUsername(newValue: wire)) != nil else {
			return address
		}
		return normalized
	}

	/// The title of a picker suggestion: its display name, else a US/NANP number as (206) 209-8768 without any
	/// prefix, else the user part (on the default domain) or the address without its scheme.
	public class func pickerSuggestionTitle(address: Address) -> String {
		if let name = address.displayName, !name.isEmpty {
			return name
		}
		let user = address.username ?? ""
		let wire = WireNumberCanonicalizer.canonicalWire(user)
		if wire.count == 11, wire.hasPrefix("1"), wire.allSatisfy({ $0.isASCII && $0.isNumber }) {
			return PhoneNumberDisplayFormatter.formatForDisplay(wire)
		}
		if address.domain == AppServices.corePreferences.defaultDomain, !user.isEmpty {
			return user
		}
		return stripSipScheme(address.asStringUriOnly())
	}

	/// Use instead of Core.searchChatRoom to find a 1-on-1 conversation with a participant from
	/// getChatPeerAddress. The search matches participants ignoring the scheme, but incoming messages
	/// are filed by exact scheme, so a basic conversation found under the other scheme is treated as
	/// no match. Must be called on the core queue.
	public class func searchOneToOneChatRoom(core: Core, params: ConferenceParams?, localAddress: Address?, participants: [Address]) -> ChatRoom? {
		guard let chatRoom = core.searchChatRoom(params: params, localAddr: localAddress, remoteAddr: nil, participants: participants) else {
			return nil
		}
		if let peer = participants.first,
		   chatRoom.hasCapability(mask: ChatRoom.Capabilities.Basic.rawValue),
		   let found = chatRoom.peerAddress,
		   found.secure != peer.secure {
			// The search returns its first match only. When conversations exist under both
			// schemes it can return the other-scheme one, so look for the exact one directly.
			let exact = core.chatRooms.first { room in
				guard room.hasCapability(mask: ChatRoom.Capabilities.Basic.rawValue),
					  room.hasCapability(mask: ChatRoom.Capabilities.OneToOne.rawValue),
					  room.state != ChatRoom.State.Deleted,
					  let roomPeer = room.peerAddress,
					  roomPeer.weakEqual(address2: peer),
					  roomPeer.secure == peer.secure else {
					return false
				}
				if let localAddress = localAddress {
					return room.localAddress?.weakEqual(address2: localAddress) ?? false
				}
				return true
			}
			if let exact = exact {
				Log.info("\(#function) Found conversation [\(exact.peerAddress?.asStringUriOnly() ?? "")] for [\(peer.asStringUriOnly())] after skipping [\(found.asStringUriOnly())], its scheme differs")
				return exact
			}
			Log.info("\(#function) Ignoring conversation [\(found.asStringUriOnly())] found for [\(peer.asStringUriOnly())], its scheme differs")
			return nil
		}
		return chatRoom
	}

	/// Reads the core's Config: after an MDM reset AppServices.config is a different instance.
	private class func isChatPeerSecure() -> Bool {
		let config = CoreContext.shared.mCore?.config ?? AppServices.config
		return config.getString(section: "app", key: "chat_peer_scheme", defaultString: "sip") == "sips"
	}
	
	/// Turns a NANP vanity number such as "1-800-FLOWERS" into digits with the standard keypad
	/// letter mapping (#34): an optional +1 or 1, a three-digit area code typed as digits, then
	/// exactly seven digits or letters with at least one letter, separators allowed anywhere.
	/// Returns nil for anything else (names, SIP usernames such as 3dprinters, plain digits,
	/// numbers with extra letters), so callers can use the input as is.
	public class func vanityNumberToDigits(_ input: String) -> String? {
		let separators: Set<Character> = [" ", "-", ".", "(", ")"]
		let stripped = String(input.trimmingCharacters(in: .whitespaces).filter { !separators.contains($0) })
		let prefix: String
		let national: Substring
		if stripped.hasPrefix("+1") {
			prefix = "+1"
			national = stripped.dropFirst(2)
		} else if stripped.count == 11 && stripped.hasPrefix("1") {
			prefix = "1"
			national = stripped.dropFirst(1)
		} else {
			prefix = ""
			national = Substring(stripped)
		}
		guard national.count == 10 else { return nil }
		let areaCode = national.prefix(3)
		guard let first = areaCode.first, ("2"..."9").contains(first),
			  areaCode.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
		let keypad: [Character: Character] = [
			"A": "2", "B": "2", "C": "2", "D": "3", "E": "3", "F": "3",
			"G": "4", "H": "4", "I": "4", "J": "5", "K": "5", "L": "5",
			"M": "6", "N": "6", "O": "6", "P": "7", "Q": "7", "R": "7", "S": "7",
			"T": "8", "U": "8", "V": "8", "W": "9", "X": "9", "Y": "9", "Z": "9"
		]
		var digits = prefix + areaCode
		var hasLetter = false
		for char in national.dropFirst(3) {
			if char.isASCII && char.isNumber {
				digits.append(char)
			} else if char.isASCII, let digit = keypad[Character(char.uppercased())] {
				digits.append(digit)
				hasLetter = true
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
			// A 1-1 text always goes to the PBX as a SIP MESSAGE. The conference server (conference factory) only
			// carries groups: a 1-1 room there reached nobody, its bridge held the messages waiting for a group.
			chatParams.backend = ChatRoom.Backend.Basic
			params.securityLevel = Conference.SecurityLevel.None
		} else {
			return nil
		}
		return params
	}

	/// Whether typing notices go to this conversation: not when its peer, or every other member of a group, is a
	/// phone number. Core queue.
	public class func sendsTypingNotices(_ room: ChatRoom) -> Bool {
		let basic = room.hasCapability(mask: ChatRoom.Capabilities.Basic.rawValue)
		return PhoneNumberPeer.sendsTypingNotices(isBasicOneToOne: basic, peerUsername: room.peerAddress?.username,
												  memberUsernames: basic ? [] : room.participants.map { $0.address?.username })
	}

	/// Whether delivered and read notices go to this conversation: not in a 1-1 text with a phone number. Core queue.
	public class func sendsReadNotices(_ room: ChatRoom) -> Bool {
		return PhoneNumberPeer.sendsReadNotices(isBasicOneToOne: room.hasCapability(mask: ChatRoom.Capabilities.Basic.rawValue),
												peerUsername: room.peerAddress?.username)
	}

	/// A 1-1 conversation an older version opened on the conference server instead of the PBX: what it sends reaches
	/// nobody (the server's bridge only carries groups).
	public class func isOneToOneOnConferenceServer(_ room: ChatRoom) -> Bool {
		return room.hasCapability(mask: ChatRoom.Capabilities.OneToOne.rawValue)
			&& room.hasCapability(mask: ChatRoom.Capabilities.Conference.rawValue)
			&& !room.hasCapability(mask: ChatRoom.Capabilities.Basic.rawValue)
	}

	/// The PBX (SIP MESSAGE) conversation with the peer of a 1-1 conversation on the conference server, under the same
	/// account; created when missing and `create` is set. Nil for any other conversation. Core queue only.
	public class func pbxConversation(for room: ChatRoom, core: Core, create: Bool) -> ChatRoom? {
		guard isOneToOneOnConferenceServer(room) else { return nil }
		guard let remote = room.participants.first?.address,
			  let account = room.account ?? core.defaultAccount,
			  let localAddress = account.params?.identityAddress,
			  let params = try? core.createConferenceParams(conference: nil) else {
			Log.warn("\(#function) No peer or account for 1-1 conversation [\(getChatRoomId(room: room))] on the conference server")
			return nil
		}
		// chat params only exist once chat is enabled
		params.chatEnabled = true
		params.groupEnabled = false
		guard let chatParams = params.chatParams else { return nil }
		params.subject = NSLocalizedString("conversation_one_to_one_hidden_subject", comment: "")
		params.account = account
		chatParams.backend = ChatRoom.Backend.Basic
		chatParams.ephemeralLifetime = 0
		params.securityLevel = Conference.SecurityLevel.None
		let peer = getChatPeerAddress(address: remote, account: account, quiet: true)
		if let existing = searchOneToOneChatRoom(core: core, params: params, localAddress: localAddress, participants: [peer]),
		   existing.hasCapability(mask: ChatRoom.Capabilities.Basic.rawValue) {
			return existing
		}
		guard create else { return nil }
		do {
			let created = try core.createChatRoom(params: params, participants: [peer])
			Log.info("\(#function) Opened the PBX conversation with [\(peer.asStringUriOnly())] for a 1-1 conversation on the conference server")
			return created
		} catch {
			Log.error("\(#function) Could not open the PBX conversation with [\(peer.asStringUriOnly())]: \(error)")
			return nil
		}
	}

	/// The conversations a list shows: a 1-1 conversation on the conference server is left out once its PBX
	/// conversation shows (has a message), so one number never has two threads. Core queue only.
	public class func withoutReplacedConferenceOneToOne(_ rooms: [ChatRoom], core: Core) -> [ChatRoom] {
		guard rooms.contains(where: { isOneToOneOnConferenceServer($0) }) else { return rooms }
		return rooms.filter { room in
			guard isOneToOneOnConferenceServer(room) else { return true }
			// texts moved to the PBX conversation at start, waiting to be ended on the server
			if let confId = ConversationAliasMerger.confId(of: room),
			   ConversationAliasMerger.toEndConfIds.contains(confId) { return false }
			guard let pbx = pbxConversation(for: room, core: core, create: false) else { return true }
			return pbx.lastMessageInHistory == nil
		}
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

	/// True for a NANP-shaped number (10 digits, 11 starting with 1, or +1 and 10 digits) or "+"
	/// followed by 8 to 15 digits. `number` is phoneNumberFromSipEntry's result.
	public class func isPhoneNumberShape(_ number: String) -> Bool {
		if number.hasPrefix("+") {
			return (8...15).contains(number.count - 1)
		}
		return number.count == 10 || (number.count == 11 && number.hasPrefix("1"))
	}

	/// The domain of a SIP address field entry (after "@", without port or parameters), or nil.
	private class func domainOfSipEntry(_ entry: String) -> String? {
		guard let at = entry.firstIndex(of: "@") else { return nil }
		let rest = entry[entry.index(after: at)...]
		let domain = rest.prefix { $0 != ":" && $0 != ";" && $0 != ">" }.trimmingCharacters(in: .whitespaces)
		return domain.isEmpty ? nil : domain
	}

	/// Moves SIP address field entries that are really phone numbers to the phone numbers, skipping
	/// numbers the contact already has (android #36). An entry on a domain other than `ownDomain`
	/// moves only if its digits are a phone number (isPhoneNumberShape); otherwise, such as
	/// 1001@partner-pbx.example.com, it stays a SIP address as typed. Other entries and their order are kept.
	/// Valid phone number or extension shape for Dec 10 decision 4.1:
	/// '+' followed by 8..15 digits, 1..10 bare digits, or 11 digits starting with '1'.
	public class func isValidPhoneNumberOrExtension(_ number: String) -> Bool {
		if number.hasPrefix("+") {
			let count = number.count - 1
			return count >= 8 && count <= 15
		}
		if number.count >= 1 && number.count <= 10 {
			return true
		}
		return number.count == 11 && number.hasPrefix("1")
	}

	public class func movePhoneNumbersOutOfSipEntries(sipAddresses: [String], phoneNumbers: [String], ownDomain: String?) -> (sipAddresses: [String], phoneNumbers: [String]) {
		var keptSipAddresses: [String] = []
		var allPhoneNumbers = phoneNumbers
		for entry in sipAddresses {
			guard !entry.isEmpty, let number = phoneNumberFromSipEntry(entry) else {
				keptSipAddresses.append(entry)
				continue
			}
			// Dec 10 decision 4.1: open SIP-to-SIP calling is not supported; any valid phone
			// number or extension typed before '@' moves to phone numbers regardless of domain,
			// while malformed digit strings (e.g. 11 digits not starting with 1) stay untouched.
			if domainOfSipEntry(entry) != nil,
			   !isValidPhoneNumberOrExtension(number) {
				keptSipAddresses.append(entry)
				continue
			}
			if !allPhoneNumbers.contains(where: { phoneNumbersMatch($0, number) }) {
				allPhoneNumbers.append(number)
			}
		}
		return (keptSipAddresses, allPhoneNumbers)
	}

	/// Returns true when `uri` starts with a `sip:` or `sips:` scheme (case-insensitive).
	public class func hasSipScheme(_ uri: String) -> Bool {
		let lower = uri.lowercased()
		return lower.hasPrefix("sip:") || lower.hasPrefix("sips:")
	}

	/// Strips a leading `sip:` or `sips:` scheme (case-insensitive) without assuming a fixed
	/// 4-character prefix (#73). Non-SIP strings are returned unchanged.
	public class func stripSipScheme(_ uri: String) -> String {
		let lower = uri.lowercased()
		if lower.hasPrefix("sips:") {
			return String(uri.dropFirst(5))
		}
		if lower.hasPrefix("sip:") {
			return String(uri.dropFirst(4))
		}
		return uri
	}

	public class func getDisplayAddress(address: Address) -> String {
		let username = address.username ?? ""
		if AppServices.corePreferences.hideSipAddresses && !username.isEmpty {
			// AN: never show a full SIP URI when they are hidden, only the formatted number/extension (android #25)
			return PhoneNumberDisplayFormatter.formatForDisplay(username)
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


/// Canonicalizes valid US/NANP numbers to Accelerate Networks' wire format (`1NXXNXXXXXX`, no '+'),
/// matching sms.callpipe.com, fusionpbx-webtexting Canonical::wire, and Android WireNumberCanonicalizer.
enum WireNumberCanonicalizer {
	private static let allowedChars = CharacterSet(charactersIn: "0123456789 .-()+")

	static func canonicalWire(_ input: String) -> String {
		let trimmed = input
			.replacingOccurrences(of: "\u{00A0}", with: " ")
			.replacingOccurrences(of: "%20", with: " ")
			.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !trimmed.isEmpty,
		      trimmed.unicodeScalars.allSatisfy({ allowedChars.contains($0) }) else {
			return input
		}
		if trimmed.count > 1 && trimmed.dropFirst().contains("+") {
			return input
		}
		let hasPlus = trimmed.hasPrefix("+")
		let digits = String(trimmed.filter { $0.isASCII && $0.isNumber })
		guard !digits.isEmpty else { return input }

		if !hasPlus && digits.count == 10 && isValidNanp10(digits) {
			return "1" + digits
		}
		if digits.count == 11 && digits.hasPrefix("1") && isValidNanp10(String(digits.dropFirst())) {
			return digits
		}
		return input
	}

	private static func isValidNanp10(_ digits: String) -> Bool {
		guard digits.count == 10 else { return false }
		let chars = Array(digits)
		guard let npaFirst = chars[0].wholeNumberValue, npaFirst >= 2,
		      let nxxFirst = chars[3].wholeNumberValue, nxxFirst >= 2 else {
			return false
		}
		return true
	}
}

/// Formats US/NANP numbers for customer display as `(NXX) NXX-XXXX` (no leading '+', no '@domain').
/// Extensions, short codes, and non-NANP international numbers pass through unchanged.
enum PhoneNumberDisplayFormatter {
	static func formatForDisplay(_ raw: String) -> String {
		var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
		for scheme in ["sips:", "sip:"] {
			if value.lowercased().hasPrefix(scheme) {
				value = String(value.dropFirst(scheme.count))
				break
			}
		}
		let userPart = (value.split(separator: "@", maxSplits: 1).first.map(String.init) ?? value)
			.trimmingCharacters(in: .whitespacesAndNewlines)
		let wire = WireNumberCanonicalizer.canonicalWire(userPart)
		if wire.count == 11 && wire.hasPrefix("1") {
			let chars = Array(wire)
			if let npaFirst = chars[1].wholeNumberValue, npaFirst >= 2,
			   let nxxFirst = chars[4].wholeNumberValue, nxxFirst >= 2 {
				let npa = String(chars[1...3])
				let nxx = String(chars[4...6])
				let line = String(chars[7...10])
				return "(\(npa)) \(nxx)-\(line)"
			}
		}
		return userPart
	}

	/// Returns the formatted subtitle to show under a contact's display name, or nil when the
	/// caller is unknown or the display name already matches the number.
	static func subtitleUnderName(displayName: String?, rawNumber: String?) -> String? {
		guard let rawNumber = rawNumber, !rawNumber.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
			return nil
		}
		let formatted = formatForDisplay(rawNumber)
		guard !formatted.isEmpty else { return nil }
		let name = (displayName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
		guard !name.isEmpty else { return nil }
		if name.caseInsensitiveCompare(formatted) == .orderedSame { return nil }
		if WireNumberCanonicalizer.canonicalWire(name) == WireNumberCanonicalizer.canonicalWire(rawNumber) {
			return nil
		}
		return formatted
	}

	/// Returns an E.164 phone number (`+12068588757`, `+447911123456`) for CallKit `.phoneNumber`
	/// handles so iOS Recents and Contacts formatting match natively, or nil for extensions / SIP URIs.
	static func e164ForCallKit(_ raw: String) -> String? {
		var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
		for scheme in ["sips:", "sip:"] {
			if value.lowercased().hasPrefix(scheme) {
				value = String(value.dropFirst(scheme.count))
				break
			}
		}
		let userPart = (value.split(separator: "@", maxSplits: 1).first.map(String.init) ?? value)
			.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !userPart.isEmpty else { return nil }
		let wire = WireNumberCanonicalizer.canonicalWire(userPart)
		if wire.count == 11 && wire.hasPrefix("1") {
			let chars = Array(wire)
			if let npaFirst = chars[1].wholeNumberValue, npaFirst >= 2,
			   let nxxFirst = chars[4].wholeNumberValue, nxxFirst >= 2 {
				return "+" + wire
			}
		}
		if userPart.hasPrefix("+") {
			let digits = String(userPart.dropFirst().filter { $0.isASCII && $0.isNumber })
			if digits.count >= 7 && digits.count <= 15 && digits == String(userPart.dropFirst()) {
				return "+" + digits
			}
		}
		return nil
	}
}
