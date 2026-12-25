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

class HistoryModel: ObservableObject, Identifiable {
	
	private var coreContext = CoreContext.shared
	
	static let TAG = "[History Model]"
	
	let id = UUID()
	
	var callLog: CallLog
	
	let isMissed: Bool
	
	@Published var callLogId: String
	/// PBX call id for calls imported from the PBX history (HistorySync), else empty
	@Published var refKey: String = ""
	@Published var subject: String
	@Published var isConf: Bool
	@Published var addressLinphone: Address
	@Published var address: String
	@Published var addressDisplay: String
	/// The peer's username when it is a phone number, shown even when SIP addresses are hidden (#69)
	@Published var phoneNumber: String
	@Published var addressName: String

	var displaySubtitle: String {
		if isConf { return "" }
		return PhoneNumberDisplayFormatter.subtitleUnderName(displayName: addressName, rawNumber: address) ?? ""
	}
	@Published var isOutgoing: Bool
	@Published var status: Call.Status
	@Published var startDate: time_t
	@Published var duration: Int
	@Published var isFriend: Bool = false
	@Published var avatarModel: ContactAvatarModel?
	@Published var chatRoom: ChatRoom?
	
	init(callLog: CallLog) {
		self.callLog = callLog
		self.isMissed = LinphoneUtils.isCallLogMissed(callLog: callLog)
		self.callLogId = ""
		self.subject = ""
		self.isConf = false
		
		self.addressLinphone = callLog.dir == .Outgoing && callLog.toAddress != nil ? callLog.toAddress! : callLog.fromAddress!
		self.address = ""
		self.addressDisplay = ""
		self.phoneNumber = ""

		self.addressName = ""
		
		self.isOutgoing = false
		
		self.status = .Success
		
		self.startDate = 0
		
		self.duration = 0
		
		self.chatRoom = nil
		
		self.initValue(callLog: callLog)
	}
	
	func initValue(callLog: CallLog) {
		coreContext.doOnCoreQueue { _ in
			let callLogTmp = callLog
			let idTmp = callLog.callId ?? ""
			let refKeyTmp = callLog.refKey ?? ""
			let confInfoTmp = callLog.conferenceInfo
			let subjectTmp = confInfoTmp != nil && confInfoTmp!.subject != nil ? confInfoTmp!.subject! : ""
			let isConfTmp = confInfoTmp != nil
			
			let addressLinphoneTmp = callLog.dir == .Outgoing && callLog.toAddress != nil ? callLog.toAddress! : callLog.fromAddress!
			
			let fallbackUsername = addressLinphoneTmp.username ?? ""
			let formattedFallback = AppServices.corePreferences.hideSipAddresses
				? PhoneNumberDisplayFormatter.formatForDisplay(fallbackUsername)
				: fallbackUsername
			let addressNameTmp = confInfoTmp != nil && confInfoTmp!.subject != nil
			? confInfoTmp!.subject!
			: (addressLinphoneTmp.displayName != nil ? addressLinphoneTmp.displayName ?? "" : formattedFallback)
			
			let addressTmp = addressLinphoneTmp.asStringUriOnly()

			let addressDisplayTmp = LinphoneUtils.getDisplayAddress(address: addressLinphoneTmp)

			let usernameTmp = addressLinphoneTmp.username ?? ""
			let usernameDigits = usernameTmp.hasPrefix("+") ? String(usernameTmp.dropFirst()) : usernameTmp
			let phoneNumberTmp = !usernameDigits.isEmpty && usernameDigits.allSatisfy({ $0.isASCII && $0.isNumber })
				? PhoneNumberDisplayFormatter.formatForDisplay(usernameTmp)
				: ""

			let isOutgoingTmp = callLog.dir == .Outgoing
			
			let statusTmp = callLog.status
			
			let startDateTmp = callLog.startDate
			
			let durationTmp = callLog.duration
			
			let chatRoomTmp = callLog.chatRoom
			
			DispatchQueue.main.async {
				self.callLog = callLogTmp
				self.callLogId = idTmp
				self.refKey = refKeyTmp
				self.subject = subjectTmp
				self.isConf = isConfTmp
				
				self.addressLinphone = addressLinphoneTmp
				self.address = addressTmp
				self.addressDisplay = addressDisplayTmp
				self.phoneNumber = phoneNumberTmp
				
				self.addressName = addressNameTmp
				
				self.isOutgoing = isOutgoingTmp
				
				self.status = statusTmp
				
				self.startDate = startDateTmp
				
				self.duration = durationTmp
				
				self.chatRoom = chatRoomTmp
			}
			
			self.refreshAvatarModel()
		}
	}
	
	func refreshAvatarModel() {
		guard let address = (self.callLog.dir == .Outgoing ? self.callLog.toAddress : self.callLog.fromAddress) else {
			DispatchQueue.main.async {
				let oldModel = self.avatarModel
				self.avatarModel = ContactAvatarModel(friend: nil, name: self.addressName, address: self.address, withPresence: false)
				CoreContext.shared.doOnCoreQueue { _ in
					_ = oldModel
				}
			}
			return
		}

		let addressFriendTmp = ContactsManager.shared.getFriendWithAddress(address: address)
		if let addressFriendTmp = addressFriendTmp {
			let addressNameTmp = self.addressName

			let avatarModelTmp = ContactsManager.shared.avatarListModel.first(where: {
				guard let friend = $0.friend else { return false }
				return friend.name == addressFriendTmp.name &&
					   friend.address?.asStringUriOnly() == addressFriendTmp.address?.asStringUriOnly()
			}) ?? ContactAvatarModel(
				friend: nil,
				name: self.addressName,
				address: self.address,
				withPresence: false
			)

			let addressFriendNameTmp = addressFriendTmp.name ?? addressNameTmp

			DispatchQueue.main.async {
				self.isFriend = true
				self.addressName = addressFriendNameTmp
				if self.avatarModel !== avatarModelTmp {
					let oldModel = self.avatarModel
					self.avatarModel = avatarModelTmp
					CoreContext.shared.doOnCoreQueue { _ in
						_ = oldModel
					}
				}
			}
		} else {
			DispatchQueue.main.async {
				let oldModel = self.avatarModel
				self.avatarModel = ContactAvatarModel(friend: nil, name: self.addressName, address: self.address, withPresence: false)
				CoreContext.shared.doOnCoreQueue { _ in
					_ = oldModel
				}
			}
		}
	}
}
