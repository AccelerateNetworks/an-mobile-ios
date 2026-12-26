/*
 * Copyright (c) 2010-2023 Belledonne Communications SARL.
 *
 * This file is part of Linphone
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
import Combine

class ContactAvatarModel: ObservableObject, Identifiable {
	let id = UUID()
	
	var friend: Friend?
	
	@Published var name: String = ""
	@Published var address: String = ""
	@Published var addressDisplay: String = ""
	@Published var addresses: [String] = []
	@Published var addressesDisplay: [String] = []
	@Published var phoneNumbersWithLabel: [(label: String, phoneNumber: String)] = []
	
	var nativeUri: String = ""
	var editable: Bool = true
	var isReadOnly: Bool = false
	// Entry of the provisioned PBX directory (read-only VCard4 list): it can still be starred
	var isDirectory: Bool = false
	var withPresence: Bool?
	
	@Published var starred: Bool = false
	
	var vcard: Vcard?
	var organization: String = ""
	var jobTitle: String = ""
	
	@Published var photo: String = ""
	@Published var lastPresenceInfo: String = ""
	@Published var presenceStatus: ConsolidatedPresence = .Offline
	@Published var pbxRinging: Bool = false
	@Published var unsafeFriend: Bool = false
	@Published var trustedFriend: Bool = false
	
	private var friendDelegate: FriendDelegate?

	deinit {
		let friend = self.friend
		let delegate = self.friendDelegate
		DispatchQueue.main.async {
			CoreContext.shared.doOnCoreQueue { _ in
				if let delegate = delegate, let friend = friend {
					friend.removeDelegate(delegate: delegate)
				}
			}
		}
	}

	init(friend: Friend?, name: String, address: String, withPresence: Bool?) {
		self.name = name
	 	self.address = address
		self.resetContactAvatarModel(friend: friend, name: name, address: address, withPresence: withPresence)
	}
	
	/// Whether any account has an end-to-end encryption (LIME) server: only then can friends have devices with a
	/// security level. Core queue.
	static func endToEndEncryptionInUse(core: Core) -> Bool {
		return core.accountList.contains { !($0.params?.limeServerUrl ?? "").isEmpty }
	}

	func resetContactAvatarModel(friend: Friend?, name: String, address: String, withPresence: Bool?) {
		CoreContext.shared.doOnCoreQueue { core in
			self.friend = friend
			let nameTmp = name
			let addressTmp = address
			var addressDisplayTmp = address
			if let parsed = try? Factory.Instance.createAddress(addr: address) {
				addressDisplayTmp = LinphoneUtils.getDisplayAddress(address: parsed)
			}
			var addressesTmp: [String] = []
			var addressesDisplayTmp: [String] = []
			if let friend = friend {
				friend.addresses.forEach { address in
					addressesTmp.append(address.asStringUriOnly())
					addressesDisplayTmp.append(LinphoneUtils.getDisplayAddress(address: address))
				}
			}
			var phoneNumbersWithLabelTmp: [(label: String, phoneNumber: String)] = []
			if let friend = friend {
				friend.phoneNumbersWithLabel.forEach { phoneNum in
					phoneNumbersWithLabelTmp.append((label: phoneNum.label ?? "", phoneNumber: phoneNum.phoneNumber))
				}
			}
			if friend == nil && !addressTmp.isEmpty {
				// No friend (e.g. LDAP contact not in any local friend list, or plain address):
				// still expose the address/phone number so callers can act on it directly
				// instead of showing an empty SIP addresses popup.
				if addressTmp.hasPrefix("sip:") {
					addressesTmp = [addressTmp]
				} else if let parsedAddress = core.interpretUrl(url: addressTmp, applyInternationalPrefix: LinphoneUtils.applyInternationalPrefix(core: core)), let username = parsedAddress.username, !username.isEmpty {
					phoneNumbersWithLabelTmp = [("", username)]
				}
			}
			let nativeUriTmp = friend?.nativeUri ?? ""
			let editableTmp = friend?.friendList?.type == .CardDAV || nativeUriTmp.isEmpty
			let isReadOnlyTmp = (friend?.isReadOnly == true) || (friend?.inList() == false)
			let isDirectoryTmp = friend?.friendList?.type == .VCard4
			let withPresenceTmp = withPresence
			let starredTmp = friend?.starred ?? false
			let vcardTmp = friend?.vcard ?? nil
			let organizationTmp = friend?.organization ?? ""
			let jobTitleTmp = friend?.jobTitle ?? ""
			var photoTmp = friend?.photo ?? ""
			
			if friend?.friendList?.type == .CardDAV && friend?.photo?.isEmpty == false {
				let fileName = "file:/" + name + ".png"
				photoTmp = fileName.replacingOccurrences(of: " ", with: "")
			}
			
			var lastPresenceInfoTmp = ""
			var presenceStatusTmp: ConsolidatedPresence = .Offline
			
			// The level comes from the devices end-to-end encryption recorded (one database query per address of the
			// friend, twice per contact before): without an account using it there are none, so it is None. About
			// 250 ms of core queue per contacts refresh with a 1,000-entry directory.
			let securityLevel = ContactAvatarModel.endToEndEncryptionInUse(core: core) ? (friend?.securityLevel ?? .None) : .None
			let unsafeFriendTmp = securityLevel == .Unsafe
			let trustedFriendTmp = securityLevel == .EndToEndEncryptedAndVerified
			
			if let friend = friend, withPresence == true {
                
				lastPresenceInfoTmp = ""
				
				presenceStatusTmp = friend.consolidatedPresence
                
				if let pbxState = ContactAvatarModel.pbxCallState(friend: friend) {
					lastPresenceInfoTmp = pbxState
				} else if friend.consolidatedPresence == .Online || friend.consolidatedPresence == .Busy {
					if friend.consolidatedPresence == .Online || friend.presenceModel?.latestActivityTimestamp != -1 {
						lastPresenceInfoTmp = (friend.consolidatedPresence == .Online) ?
						"Online" : self.getCallTime(startDate: friend.presenceModel!.latestActivityTimestamp)
					} else {
						lastPresenceInfoTmp = "Away"
					}
				}
				
				if let delegate = self.friendDelegate {
					self.friend?.removeDelegate(delegate: delegate)
					self.friendDelegate = nil
				}
				
				self.addFriendDelegate()
				self.refreshPbxStatus()
			}
			
			DispatchQueue.main.async {
				self.name = nameTmp
				self.address = addressTmp
				self.addressDisplay = addressDisplayTmp
				self.addresses = addressesTmp
				self.addressesDisplay = addressesDisplayTmp
				self.phoneNumbersWithLabel = phoneNumbersWithLabelTmp
				self.nativeUri = nativeUriTmp
				self.editable = editableTmp
				self.isReadOnly = isReadOnlyTmp
				self.isDirectory = isDirectoryTmp
				self.withPresence = withPresenceTmp
				self.starred = starredTmp
				self.vcard = vcardTmp
				self.organization = organizationTmp
				self.jobTitle = jobTitleTmp
				self.photo = photoTmp
				self.lastPresenceInfo = lastPresenceInfoTmp
				self.presenceStatus = presenceStatusTmp
				self.unsafeFriend = unsafeFriendTmp
				self.trustedFriend = trustedFriendTmp
			}
		}
	}
	
	/// PBX extension state from FreeSWITCH presence (per-extension SUBSCRIBE through Flexisip): basic=open with
	/// activity on-the-phone and a note "Ring <number>" while ringing, "Talk <number>" / "Call <number>" on a call.
	/// Returns "Ringing", "On a call" or nil when the friend is not in a PBX call state. A ringing extension can be
	/// picked up by dialing **<extension>.
	static func pbxCallState(friend: Friend) -> String? {
		guard friend.consolidatedPresence == .Busy, let model = friend.presenceModel else { return nil }
		let note = model.getNote(lang: nil)?.content.trimmingCharacters(in: .whitespaces) ?? ""
		if note.lowercased().hasPrefix("ring") {
			return String(localized: "contact_presence_status_ringing")
		}
		if model.activity?.type == .OnThePhone {
			return String(localized: "contact_presence_status_on_a_call")
		}
		return nil
	}

	/// Recomputes the shown status from FreeSWITCH presence plus the directory status feed (DND, registered).
	/// Call on the core queue.
	func refreshPbxStatus() {
		guard let friend = self.friend else { return }
		let latestActivityTimestamp = friend.presenceModel?.latestActivityTimestamp ?? -1
		var presence = friend.consolidatedPresence
		let pbxState = ContactAvatarModel.pbxCallState(friend: friend)
		let ringing = pbxState != nil && (friend.presenceModel?.getNote(lang: nil)?.content ?? "").lowercased().hasPrefix("ring")
		var info: String
		let ext = ContactAvatarModel.pbxExtension(friend: friend)
		if pbxState == nil, let ext = ext, ContactsManager.shared.pbxDnd.contains(ext) {
			presence = .DoNotDisturb
		} else if pbxState == nil, presence == .Offline, let ext = ext, ContactsManager.shared.pbxRegistered?.contains(ext) == true {
			presence = .Online // registered on another SIP profile than the one the subscription reached
		}
		if let pbxState = pbxState {
			info = pbxState
		} else if presence == .DoNotDisturb {
			info = String(localized: "contact_presence_status_do_not_disturb")
		} else if presence == .Online {
			info = "Online"
		} else if presence == .Busy {
			info = latestActivityTimestamp != -1 ? "" : "Away"
		} else {
			info = ""
		}
		let presenceTmp = presence
		DispatchQueue.main.async {
			self.presenceStatus = presenceTmp
			if presenceTmp == .Busy && pbxState == nil && latestActivityTimestamp != -1 {
				self.lastPresenceInfo = self.getCallTime(startDate: latestActivityTimestamp)
			} else {
				self.lastPresenceInfo = info
			}
			self.pbxRinging = ringing
		}
	}

	/// The extension number when this friend has a SIP address on the default account's domain
	static func pbxExtension(friend: Friend) -> String? {
		guard let core = friend.core, let domain = (core.defaultAccount ?? core.accountList.first)?.params?.domain else { return nil }
		return friend.addresses.first(where: { $0.domain == domain })?.username
	}

	func addFriendDelegate() {
		friendDelegate = FriendDelegateStub(onPresenceReceived: { [weak self] (_: Friend) in
			self?.refreshPbxStatus()
		})
		
		if friend != nil && friendDelegate != nil {
			friend!.addDelegate(delegate: friendDelegate!)
		}
	}
	
	func removeFriendDelegate() {
		if let delegate = friendDelegate {
			DispatchQueue.main.async {
				self.presenceStatus = .Offline
			}
			if let friendTmp = friend {
				friendTmp.removeDelegate(delegate: delegate)
			}
			friendDelegate = nil
		}
	}
	
	func getCallTime(startDate: time_t) -> String {
		let timeInterval = TimeInterval(startDate)
		
		let myNSDate = Date(timeIntervalSince1970: timeInterval)
		
		if Calendar.current.isDateInToday(myNSDate) {
			let formatter = DateFormatter()
			formatter.dateFormat = Locale.current.identifier == "fr_FR" ? "HH:mm" : "h:mm a"
			return "Online today at " + formatter.string(from: myNSDate)
		} else if Calendar.current.isDateInYesterday(myNSDate) {
			let formatter = DateFormatter()
			formatter.dateFormat = Locale.current.identifier == "fr_FR" ? "HH:mm" : "h:mm a"
			return "Online yesterday at " + formatter.string(from: myNSDate)
		} else if Calendar.current.isDate(myNSDate, equalTo: .now, toGranularity: .year) {
			let formatter = DateFormatter()
			formatter.dateFormat = Locale.current.identifier == "fr_FR" ? "dd/MM | HH:mm" : "MM/dd | h:mm a"
			return "Online on " + formatter.string(from: myNSDate)
		} else {
			let formatter = DateFormatter()
			formatter.dateFormat = Locale.current.identifier == "fr_FR" ? "dd/MM/yy | HH:mm" : "MM/dd/yy | h:mm a"
			return "Online on " + formatter.string(from: myNSDate)
		}
	}
	
	static func getAvatarModelFromAddress(address: Address, completion: @escaping (ContactAvatarModel) -> Void) {
		ContactsManager.shared.getFriendWithAddressInCoreQueue(address: address) { resultFriend in
			if let addressFriend = resultFriend {
				if addressFriend.address != nil {
					var avatarModel = ContactsManager.shared.avatarListModel.first(where: {
						$0.friend != nil && $0.friend!.name == addressFriend.name && $0.friend!.address != nil
						&& $0.friend!.address!.asStringUriOnly() == addressFriend.address!.asStringUriOnly()
					})
					
					if avatarModel == nil {
						avatarModel = ContactAvatarModel(friend: addressFriend, name: addressFriend.name ?? "", address: addressFriend.address!.asStringUriOnly(), withPresence: false)
					}
					completion(avatarModel!)
				} else if !addressFriend.phoneNumbers.isEmpty {
					var avatarModel = ContactsManager.shared.avatarListModel.first(where: {
						$0.friend != nil && $0.friend!.name == addressFriend.name && !$0.friend!.phoneNumbers.isEmpty
						&& $0.friend!.phoneNumbers == addressFriend.phoneNumbers
					})
					
					if avatarModel == nil {
						avatarModel = ContactAvatarModel(friend: addressFriend, name: addressFriend.name ?? "", address: addressFriend.phoneNumbers.first ?? addressFriend.address?.asStringUriOnly() ?? "", withPresence: false)
					}
					
					completion(avatarModel!)
				} else {
					var name = ""
					if address.displayName != nil {
						name = address.displayName!
					} else if address.username != nil {
						name = PhoneNumberDisplayFormatter.formatForDisplay(address.username!)
					} else {
						name = LinphoneUtils.stripSipScheme(address.asStringUriOnly())
					}
					completion(ContactAvatarModel(friend: nil, name: name, address: address.asStringUriOnly(), withPresence: false))
				}
			} else {
				var name = ""
				if address.displayName != nil {
					name = address.displayName!
				} else if address.username != nil {
					name = PhoneNumberDisplayFormatter.formatForDisplay(address.username!)
				} else {
					name = LinphoneUtils.stripSipScheme(address.asStringUriOnly())
				}
				completion(ContactAvatarModel(friend: nil, name: name, address: address.asStringUriOnly(), withPresence: false))
			}
		}
	}
}
