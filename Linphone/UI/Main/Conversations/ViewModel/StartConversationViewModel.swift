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

import linphonesw
import Combine
import SwiftUI

// swiftlint:disable line_length
class StartConversationViewModel: ObservableObject {
	
	static let TAG = "[StartConversationViewModel]"
	
	private var coreContext = CoreContext.shared
	
	@Published var searchField: String = ""
	
	var domain: String = ""
	
	@Published var messageText: String = ""
	/// What a share from another app puts in the message field (SharedText.messageText): goes in the conversation the user
	/// picks here, once it is open (kept for another try when it could not be created). Main thread.
	var pendingComposerText: String?
	
	@Published var participants: [SelectedAddressModel] = []
	
	@Published var hideGroupChatButton: Bool = false
	@Published var operationGroupInProgress: Bool = false
	/// Why the last group creation failed, shown in the subject popup; the subject and members stay for a retry
	@Published var groupCreationError: String?
	/// The group room being created (core queue only)
	private var pendingGroupRoom: ChatRoom?
	@Published var operationOneToOneInProgress: Bool = false
	@Published var displayedConversation: ConversationModel? {
		didSet {
			if displayedConversation != nil { takePendingComposerText() }
		}
	}
	
	
	private var chatRoomDelegate: ChatRoomDelegate?
	
	init() {
		coreContext.doOnCoreQueue { core in
			self.domain = core.defaultAccount?.params?.domain ?? ""
			self.updateGroupChatButtonVisibility(core: core)
		}
	}
	
	func updateGroupChatButtonVisibility(core: Core) {
		let hideGroupChat = !LinphoneUtils.isGroupChatAvailable(core: core)
		DispatchQueue.main.async {
			self.hideGroupChatButton = hideGroupChat
		}
	}
	
	func addParticipants(participantsToAdd: [SelectedAddressModel]) {
		var list = participants
		for selectedAddr in participantsToAdd {
			if let found = list.first(where: { $0.address.weakEqual(address2: selectedAddr.address) }) {
				Log.info("\(StartConversationViewModel.TAG) Participant \(found.address.asStringUriOnly()) already in list, skipping")
				continue
			}
			
			list.append(selectedAddr)
			Log.info("\(StartConversationViewModel.TAG) Added participant \(selectedAddr.address.asStringUriOnly())")
		}
		Log.info("\(StartConversationViewModel.TAG) [\(list.count - participants.count) participants added, now there are \(list.count) participants in list")
		
		participants = list
	}
	
	/// - Parameter members: the members, titled by their numbers, in place of the picked participants and the typed
	///   subject (several numbers typed or pasted in the search)
	func createGroupChatRoom(members: [Address]? = nil) {
		let pickedParticipants = members == nil ? self.participants.map { $0.address } : []
		let typedSubject = self.messageText
		coreContext.doOnCoreQueue { core in
			let account = core.defaultAccount
			if account == nil {
				Log.error(
					"\(StartConversationViewModel.TAG) No default account found, can't create group conversation!"
				)
				return
			}
			
			DispatchQueue.main.async {
				self.groupCreationError = nil
				self.operationGroupInProgress = true
			}
			
			let groupChatRoomSubject = members.map { list in
				list.map { LinphoneUtils.pickerSuggestionTitle(address: $0) }.joined(separator: ", ")
			} ?? typedSubject
			do {
				let chatRoomParams = try core.createConferenceParams(conference: nil)
				chatRoomParams.chatEnabled = true
				chatRoomParams.groupEnabled = true
				chatRoomParams.subject = groupChatRoomSubject
				chatRoomParams.securityLevel = Conference.SecurityLevel.EndToEnd
				chatRoomParams.account = account
				
				if let chatParams = chatRoomParams.chatParams {
					chatParams.ephemeralLifetime = 0 // Make sure ephemeral is disabled by default
					
					if LinphoneUtils.isEndToEndEncryptedChatAvailable(core: core) {
						chatRoomParams.securityLevel = Conference.SecurityLevel.EndToEnd
					} else {
						chatRoomParams.securityLevel = Conference.SecurityLevel.None
					}
					
				}
				
				// The group server matches members against the PBX's registrations, which have no plus: a member
				// sent as +1XXXXXXXXXX is unknown to it and the group is refused for want of members
				var participantsTmp: [Address] = []
				(members ?? pickedParticipants).forEach { member in
					let address = LinphoneUtils.pbxNumberAddress(address: member, account: account)
					if !participantsTmp.contains(where: { $0.weakEqual(address2: address) }) {
						participantsTmp.append(address)
					}
				}
				Log.info("\(StartConversationViewModel.TAG) Group members: \(participantsTmp.map { $0.asStringUriOnly() })")
				
				if account!.params != nil {
					let chatRoom = try core.createChatRoom(params: chatRoomParams, participants: participantsTmp)
					
					if chatRoomParams.chatParams != nil && chatRoomParams.chatParams!.backend == ChatRoom.Backend.FlexisipChat {
						if chatRoom.state == ChatRoom.State.Created {
							let id = LinphoneUtils.getChatRoomId(room: chatRoom)
							Log.info(
								"\(StartConversationViewModel.TAG) Group conversation \(id) \(groupChatRoomSubject) has been created"
							)
							
							let model = ConversationModel(chatRoom: chatRoom)
							DispatchQueue.main.async {
								self.participants.removeAll()
								self.displayedConversation = model
								self.operationGroupInProgress = false
							}
						} else if chatRoom.state == ChatRoom.State.CreationFailed {
							Log.error("\(StartConversationViewModel.TAG) Conversation \(groupChatRoomSubject) creation failed at once")
							self.groupCreationFailed(core: core, chatRoom: chatRoom, reason: .refused)
						} else {
							Log.info(
								"\(StartConversationViewModel.TAG) Conversation \(groupChatRoomSubject) isn't in Created state yet, wait for it"
							)
							self.pendingGroupRoom = chatRoom
							self.chatRoomAddDelegate(core: core, chatRoom: chatRoom)
						}
					} else {
						let id = LinphoneUtils.getChatRoomId(room: chatRoom)
						Log.info("\(StartConversationViewModel.TAG) Conversation successfully created \(id) \(groupChatRoomSubject)")
						
						let model = ConversationModel(chatRoom: chatRoom)
						DispatchQueue.main.async {
							self.participants.removeAll()
							self.displayedConversation = model
							self.operationGroupInProgress = false
						}
					}
				}
			} catch let error {
				Log.error("\(StartConversationViewModel.TAG) Failed to create group conversation \(groupChatRoomSubject)!")
				Log.error("\(StartConversationViewModel.TAG) \(error)")
				self.groupCreationFailed(core: core, chatRoom: nil, reason: .refused)
			}
		}
	}
	
	/// The conversation the user picked is open: the shared text goes in its message field. Main thread.
	private func takePendingComposerText() {
		if let text = pendingComposerText {
			SharedMainViewModel.shared.composerPrefill = text
			pendingComposerText = nil
		}
	}

	func createOneToOneChatRoomWith(remote: Address) {
		CoreContext.shared.doOnCoreQueue { core in
			let account = core.defaultAccount
			if account == nil {
				Log.error(
					"\(StartConversationViewModel.TAG) No default account found, can't create conversation with \(remote.asStringUriOnly())"
				)
				return
			}
			
			DispatchQueue.main.async {
				self.operationOneToOneInProgress = true
			}
			
			do {
				guard let params = LinphoneUtils.getChatRoomParamsForOneToOneConversationWithAddress(address: remote) else {
					Log.error(
						"\(StartConversationViewModel.TAG) Account is in secure mode, can't chat with SIP address of different domain \(remote.asStringUriOnly())"
					)
					
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
						self.operationOneToOneInProgress = false
						ToastViewModel.shared.show("Failed_to_create_conversation_error")
					}
					return
				}
				
				let participants = [LinphoneUtils.getChatPeerAddress(address: remote)]
				let localAddress = account?.params?.identityAddress
				let existingChatRoom = LinphoneUtils.searchOneToOneChatRoom(core: core, params: params, localAddress: localAddress, participants: participants)
				if existingChatRoom == nil {
					Log.info(
						"\(StartConversationViewModel.TAG) No existing 1-1 conversation between local account \(localAddress?.asStringUriOnly() ?? "") and remote \(remote.asStringUriOnly()) was found for given parameters, let's create it"
					)
					
					do {
						let chatRoom = try core.createChatRoom(params: params, participants: participants)
						if params.chatParams?.backend == ChatRoom.Backend.FlexisipChat {
							let state = chatRoom.state
							if state == ChatRoom.State.Created {
								let chatRoomId = LinphoneUtils.getConversationId(chatRoom: chatRoom)
								Log.info("\(StartConversationViewModel.TAG) 1-1 conversation \(chatRoomId) has been created")
								
								let model = ConversationModel(chatRoom: chatRoom)
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
									self.displayedConversation = model
									self.operationOneToOneInProgress = false
								}
							} else {
								Log.info("\(StartConversationViewModel.TAG) Conversation isn't in Created state yet (state is \(state)), wait for it")
								self.chatRoomAddDelegate(core: core, chatRoom: chatRoom)
							}
						} else {
							let chatRoomId = LinphoneUtils.getConversationId(chatRoom: chatRoom)
							Log.info("\(StartConversationViewModel.TAG) Conversation successfully created \(chatRoomId)")
							
							let model = ConversationModel(chatRoom: chatRoom)
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
								self.displayedConversation = model
								self.operationOneToOneInProgress = false
							}
						}
					} catch {
						Log.error("\(StartConversationViewModel.TAG) Failed to create 1-1 conversation with \(remote.asStringUriOnly())")
						
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
							self.operationOneToOneInProgress = false
							ToastViewModel.shared.show("Failed_to_create_conversation_error")
						}
					}
				} else {
					Log.warn(
						"\(StartConversationViewModel.TAG) A 1-1 conversation between local account \(localAddress?.asStringUriOnly() ?? "") and remote \(remote.asStringUriOnly()) for given parameters already exists!"
					)
					let model = ConversationModel(chatRoom: existingChatRoom!)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
						self.displayedConversation = model
						self.operationOneToOneInProgress = false
					}
				}
			} catch {
			}
		}
	}
	
	func chatRoomAddDelegate(core: Core, chatRoom: ChatRoom) {
		self.chatRoomDelegate = ChatRoomDelegateStub(onStateChanged: { (chatRoom: ChatRoom, state: ChatRoom.State) in
			let state = chatRoom.state
			let chatRoomId = LinphoneUtils.getChatRoomId(room: chatRoom)
			// The server can refuse the new room and the SDK then goes from CreationPending straight to
			// Deleted without CreationFailed: stop waiting on any end state, never leave the spinner up
			if state == ChatRoom.State.CreationFailed || state == ChatRoom.State.Terminated
				|| state == ChatRoom.State.TerminationFailed || state == ChatRoom.State.Deleted {
				Log.error("\(StartConversationViewModel.TAG) Conversation \(chatRoomId) creation has failed (state \(state))!")
				if let chatRoomDelegate = self.chatRoomDelegate {
					chatRoom.removeDelegate(delegate: chatRoomDelegate)
				}
				self.chatRoomDelegate = nil
				self.creationFailed(core: core, chatRoom: chatRoom,
									reason: state == ChatRoom.State.CreationFailed ? .refused : .closed)
			}
		}, onConferenceJoined: { (chatRoom: ChatRoom, _: EventLog) in
			let state = chatRoom.state
			let id = LinphoneUtils.getChatRoomId(room: chatRoom)
			Log.info("\(StartConversationViewModel.TAG) Conversation \(id) \(chatRoom.subject ?? "") state changed: \(state)")
			if state == ChatRoom.State.Created {
				Log.info("\(StartConversationViewModel.TAG) Conversation \(id) successfully created")
				if let chatRoomDelegate = self.chatRoomDelegate {
					chatRoom.removeDelegate(delegate: chatRoomDelegate)
				}
				self.chatRoomDelegate = nil
				
				self.pendingGroupRoom = nil
				let model = ConversationModel(chatRoom: chatRoom)
				DispatchQueue.main.async {
					if self.operationGroupInProgress {
						self.participants.removeAll()
					}
					self.displayedConversation = model
					self.operationOneToOneInProgress = false
					self.operationGroupInProgress = false
				}
			} else if state == ChatRoom.State.CreationFailed {
				Log.error("\(StartConversationViewModel.TAG) Conversation \(id) creation has failed!")
				if let chatRoomDelegate = self.chatRoomDelegate {
					chatRoom.removeDelegate(delegate: chatRoomDelegate)
				}
				self.chatRoomDelegate = nil
				self.creationFailed(core: core, chatRoom: chatRoom, reason: .refused)
			}
		})
		chatRoom.addDelegate(delegate: self.chatRoomDelegate!)
		// Give up after 30 s if the server never answers, so the overlay cannot hang forever
		let waitingDelegate = self.chatRoomDelegate
		DispatchQueue.main.asyncAfter(deadline: .now() + 30) {
			CoreContext.shared.doOnCoreQueue { core in
				guard let waitingDelegate = waitingDelegate, (self.chatRoomDelegate as AnyObject?) === (waitingDelegate as AnyObject),
					  chatRoom.state != ChatRoom.State.Created else { return }
				Log.error("\(StartConversationViewModel.TAG) Conversation still not created after 30 s (state \(chatRoom.state)), giving up")
				chatRoom.removeDelegate(delegate: waitingDelegate)
				self.chatRoomDelegate = nil
				self.creationFailed(core: core, chatRoom: chatRoom, reason: .noAnswer)
			}
		}
	}
	
	enum GroupCreationFailure {
		/// the server answered the creation request with an error (488 "less than 2 participants" when it cannot reach the members)
		case refused
		/// the server ended the new room before it was set up
		case closed
		/// no answer within 30 s
		case noAnswer
	}
	
	/// A room the server did not create is deleted here so no dead group stays in the list. Core queue only.
	private func creationFailed(core: Core?, chatRoom: ChatRoom, reason: GroupCreationFailure) {
		guard chatRoom === pendingGroupRoom else {
			// 1-1 conversation: keep the old behaviour (toast only)
			DispatchQueue.main.async {
				self.operationOneToOneInProgress = false
				self.operationGroupInProgress = false
				ToastViewModel.shared.show("Failed_to_create_conversation_error")
			}
			return
		}
		pendingGroupRoom = nil
		groupCreationFailed(core: core, chatRoom: chatRoom, reason: reason)
	}
	
	/// Core queue only. The subject and members are kept so the user can try again from the same popup.
	private func groupCreationFailed(core: Core?, chatRoom: ChatRoom?, reason: GroupCreationFailure) {
		if let chatRoom, let core, chatRoom.state != ChatRoom.State.Deleted {
			let id = LinphoneUtils.getChatRoomId(room: chatRoom)
			// Not from inside the room's own state callback: the SDK is still using the room there
			coreContext.doOnCoreQueue { _ in
				Log.info("\(StartConversationViewModel.TAG) Deleting group \(id) the server did not create")
				core.deleteChatRoom(chatRoom: chatRoom)
			}
		}
		let message: String
		switch reason {
		case .refused:
			message = String(localized: "conversation_group_creation_refused",
							 defaultValue: "Could not create the group: the server refused it. Check the members' numbers and try again.")
		case .closed:
			message = String(localized: "conversation_group_creation_closed",
							 defaultValue: "Could not create the group: the server closed it. Try again.")
		case .noAnswer:
			message = String(localized: "conversation_group_creation_no_answer",
							 defaultValue: "Could not create the group: no answer from the server. Try again.")
		}
		DispatchQueue.main.async {
			self.groupCreationError = message
			self.operationOneToOneInProgress = false
			self.operationGroupInProgress = false
		}
	}
	
	public static func isEndToEndEncryptionMandatory() -> Bool {
		return false // TODO: Will be done later in SDK
	}
}

// swiftlint:enable line_length
