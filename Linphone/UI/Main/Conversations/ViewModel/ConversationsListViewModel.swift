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
import Combine
import SwiftUI

// swiftlint:disable line_length
class ConversationsListViewModel: ObservableObject {
	
	static let TAG = "[ConversationsListViewModel]"
	
	private var coreContext = CoreContext.shared
	private var contactsManager = ContactsManager.shared
	private var sharedMainViewModel = SharedMainViewModel.shared
	
	private var coreConversationDelegate: CoreDelegate?
	
	@Published var currentFilter: String = ""
	@Published var displayedConversation: ConversationModel?
	@Published var conversationsList: [ConversationModel] = []
	
	var targetConversation: ConversationModel?
	var selectedConversation: ConversationModel?
	
	private var chatRoomDelegate: ChatRoomDelegate?
	private var historyImportObserver: NSObjectProtocol?
	
	init() {
		computeChatRoomsList()
		addConversationDelegate()
		// Imported messages fire no core callback (HistorySync)
		historyImportObserver = NotificationCenter.default.addObserver(forName: .anHistoryImported, object: nil, queue: .main) { [weak self] note in
			self?.updateConversations(ids: note.userInfo?["rooms"] as? [String] ?? [])
		}
	}
	
	deinit {
		if let historyImportObserver { NotificationCenter.default.removeObserver(historyImportObserver) }
	}
	
	/// Core start the list was last built in: its chat rooms belong to that start. Core queue only.
	private var builtInCoreStart = -1

	/// On every return to the foreground: the list is built again only when the core was restarted meanwhile (it is
	/// stopped in the background), because the rooms the rows hold are then gone. Otherwise the core callbacks kept it
	/// current; a full rebuild takes about 0.9 s of core queue with 350 conversations.
	func refreshOnForeground() {
		coreContext.doOnCoreQueue { _ in
			if self.builtInCoreStart == self.coreContext.coreStartCount {
				Log.info("\(ConversationsListViewModel.TAG) Same core start, conversations list kept")
				SharedMainViewModel.shared.updateUnreadMessagesCount()
				return
			}
			self.computeChatRoomsList()
		}
	}

	/// After a history import: rebuilds only the conversations that received messages and moves them to their place
	/// by last update, instead of all of them. The whole list is built again while a filter is active, when the list
	/// is empty or when the core was restarted since it was built.
	func updateConversations(ids: [String]) {
		let activeFilter = self.currentFilter
		let wanted = Set(ids)
		guard !wanted.isEmpty, activeFilter.isEmpty, !conversationsList.isEmpty else {
			computeChatRoomsList()
			return
		}
		coreContext.doOnCoreQueue { core in
			guard self.builtInCoreStart == self.coreContext.coreStartCount,
				  let localAddress = core.defaultAccount?.params?.identityAddress else {
				self.computeChatRoomsList()
				return
			}
			let started = CFAbsoluteTimeGetCurrent()
			var models: [ConversationModel] = []
			for id in wanted {
				guard let chatRoom = core.searchChatRoomByIdentifier(identifier: id),
					  let roomLocal = chatRoom.localAddress, localAddress.weakEqual(address2: roomLocal) else { continue }
				models.append(ConversationModel(chatRoom: chatRoom))
			}
			Log.info("\(ConversationsListViewModel.TAG) History import: \(models.count) of \(wanted.count) conversation(s) updated in \(Int((CFAbsoluteTimeGetCurrent() - started) * 1000)) ms")
			DispatchQueue.main.async {
				guard self.currentFilter.isEmpty else {
					self.filterConversations(filter: self.currentFilter)
					return
				}
				let updatedIds = Set(models.map { $0.id })
				var list = self.conversationsList.filter { !updatedIds.contains($0.id) }
				for model in models.sorted(by: { $0.lastUpdateTime > $1.lastUpdateTime }) {
					let index = list.firstIndex(where: { $0.lastUpdateTime < model.lastUpdateTime }) ?? list.count
					list.insert(model, at: index)
				}
				self.conversationsList = list
			}
			SharedMainViewModel.shared.updateUnreadMessagesCount()
		}
	}

	// Core queue only: a newer build makes an unfinished one stop.
	private var listBuildGeneration = 0
	private static let listBuildChunk = 40
	
	func computeChatRoomsList() {
		let activeFilter = self.currentFilter
		coreContext.doOnCoreQueue { core in
			self.builtInCoreStart = self.coreContext.coreStartCount
			if let account = core.defaultAccount {
				self.listBuildGeneration += 1
				let rooms = LinphoneUtils.withoutReplacedConferenceOneToOne(account.filterChatRooms(filter: activeFilter), core: core)
				self.buildConversations(account: account, filter: activeFilter, rooms: rooms, from: 0, built: [],
										generation: self.listBuildGeneration, started: CFAbsoluteTimeGetCurrent())
			}
		}
	}
	
	/// Builds the models a chunk at a time and lets other core work run between chunks: each model reads its
	/// conversation's last message from the database, and 450 conversations held the core queue about 300 ms
	/// after every core restart. The list is published once, complete; a conversation that got a message or
	/// appeared while the chunks ran is built again from its current state.
	private func buildConversations(account: Account, filter: String, rooms: [ChatRoom], from: Int,
									built: [(model: ConversationModel, updated: time_t)], generation: Int,
									started: CFAbsoluteTime) {
		guard generation == listBuildGeneration else { return }
		guard coreContext.mCore.globalState == .On else {
			// stopped half way: build again at the next start or foreground
			builtInCoreStart = -1
			return
		}
		var built = built
		let end = min(rooms.count, from + ConversationsListViewModel.listBuildChunk)
		for index in from..<end {
			let room = rooms[index]
			built.append((ConversationModel(chatRoom: room), room.lastUpdateTime))
		}
		if end < rooms.count {
			coreQueue.async {
				self.buildConversations(account: account, filter: filter, rooms: rooms, from: end, built: built,
										generation: generation, started: started)
			}
			return
		}
		var models: [ConversationModel] = []
		if from == 0 {
			models = built.map { $0.model }
		} else {
			var byId: [String: (model: ConversationModel, updated: time_t)] = [:]
			for entry in built { byId[entry.model.id] = entry }
			var rebuilt = 0
			for room in LinphoneUtils.withoutReplacedConferenceOneToOne(account.filterChatRooms(filter: filter), core: coreContext.mCore) {
				if let entry = byId[LinphoneUtils.getChatRoomId(room: room)], entry.updated == room.lastUpdateTime {
					models.append(entry.model)
				} else {
					models.append(ConversationModel(chatRoom: room))
					rebuilt += 1
				}
			}
			if rebuilt > 0 {
				Log.info("\(ConversationsListViewModel.TAG) \(rebuilt) conversation(s) changed while the list was built")
			}
		}
		Log.info("\(ConversationsListViewModel.TAG) Conversations list built: \(models.count) in \(Int((CFAbsoluteTimeGetCurrent() - started) * 1000)) ms")
		
		DispatchQueue.main.async {
			self.conversationsList = models
		}
		
		SharedMainViewModel.shared.updateUnreadMessagesCount()
	}
	
	func updateChatRoomsList() {
		let conversationsListSnapshot = self.conversationsList
		let avatarListModelSnapshot = self.contactsManager.avatarListModel
		// Snapshot @Published element properties to avoid reading them on the core queue
		let participantsByConversation = conversationsListSnapshot.map { (model: $0, participants: $0.participantsAddress) }
		let avatarAddresses = avatarListModelSnapshot.map { (avatar: $0, address: $0.address) }
		CoreContext.shared.doOnCoreQueue { _ in
			if !participantsByConversation.isEmpty {
				// participant address -> conversations with it, in list order: each contact looks up its conversations
				// instead of scanning every conversation (1,000 contacts x 450 conversations before)
				var conversationsByParticipant: [String: [(model: ConversationModel, participants: [String])]] = [:]
				participantsByConversation.forEach { conversationModel, participantsAddress in
					for participant in Set(participantsAddress) {
						conversationsByParticipant[participant, default: []].append((conversationModel, participantsAddress))
					}
				}
				avatarAddresses.forEach { contactAvatarModel, contactAddress in
					(conversationsByParticipant[contactAddress] ?? []).forEach { conversationModel, participantsAddress in
						if participantsAddress.contains(contactAddress) {
							if conversationModel.isGroup && participantsAddress.count > 1 {
								if let lastMessage = conversationModel.chatRoom.lastMessageInHistory, let fromAddress = lastMessage.fromAddress, fromAddress.asStringUriOnly().contains(contactAddress) {
									var fromAddressFriend = self.contactsManager.getFriendWithAddress(address: fromAddress)?.name
									
									if !lastMessage.isOutgoing && lastMessage.chatRoom != nil && !lastMessage.chatRoom!.hasCapability(mask: ChatRoom.Capabilities.OneToOne.rawValue) {
										if fromAddressFriend == nil {
											if let displayName = fromAddress.displayName {
												fromAddressFriend = displayName + ": "
											} else if let username = fromAddress.username {
												fromAddressFriend = username + ": "
											} else {
												fromAddressFriend = LinphoneUtils.stripSipScheme(fromAddress.asStringUriOnly()) + ": "
											}
										} else {
											fromAddressFriend! += ": "
										}
									} else {
										fromAddressFriend = nil
									}
									
									let lastMessagePrefixTextTmp = (fromAddressFriend ?? "")
									
									DispatchQueue.main.async {
										if let index = self.conversationsList.firstIndex(where: { $0.chatRoom === conversationModel.chatRoom }) {
											conversationModel.lastMessagePrefixText = lastMessagePrefixTextTmp
											self.conversationsList[index].lastMessagePrefixText = lastMessagePrefixTextTmp
										} else {
											conversationModel.lastMessagePrefixText = lastMessagePrefixTextTmp
										}
									}
								}
							} else if !conversationModel.isGroup, let firstParticipantAddress = participantsAddress.first, firstParticipantAddress.contains(contactAddress) {
								DispatchQueue.main.async {
									if let index = self.conversationsList.firstIndex(where: { $0.chatRoom === conversationModel.chatRoom }) {
										conversationModel.avatarModel = contactAvatarModel
										conversationModel.subject = contactAvatarModel.name
										self.conversationsList[index].avatarModel = contactAvatarModel
									} else {
										conversationModel.avatarModel = contactAvatarModel
										conversationModel.subject = contactAvatarModel.name
									}
								}
							}
						}
					}
				}
			}
		}
	}
	
	func updateChatRoom(address: String) {
		let conversationsListSnapshot = self.conversationsList
		let avatarListModelSnapshot = self.contactsManager.avatarListModel
		// Snapshot @Published element properties to avoid reading them on the core queue
		let participantsByConversation = conversationsListSnapshot.map { (model: $0, participants: $0.participantsAddress) }
		guard let contactAvatarModel = avatarListModelSnapshot.first(where: { $0.addresses.contains(address) }) else { return }
		let contactAddress = contactAvatarModel.address
		CoreContext.shared.doOnCoreQueue { _ in
			participantsByConversation.forEach { conversationModel, participantsAddress in
				if participantsAddress.contains(contactAddress) {
					if conversationModel.isGroup && participantsAddress.count > 1 {
						if let lastMessage = conversationModel.chatRoom.lastMessageInHistory, let fromAddress = lastMessage.fromAddress, fromAddress.asStringUriOnly().contains(contactAddress) {
							var fromAddressFriend = self.contactsManager.getFriendWithAddress(address: fromAddress)?.name
							
							if !lastMessage.isOutgoing && lastMessage.chatRoom != nil && !lastMessage.chatRoom!.hasCapability(mask: ChatRoom.Capabilities.OneToOne.rawValue) {
								if fromAddressFriend == nil {
									if let displayName = fromAddress.displayName {
										fromAddressFriend = displayName + ": "
									} else if let username = fromAddress.username {
										fromAddressFriend = username + ": "
									} else {
										fromAddressFriend = LinphoneUtils.stripSipScheme(fromAddress.asStringUriOnly()) + ": "
									}
								} else {
									fromAddressFriend! += ": "
								}
							} else {
								fromAddressFriend = nil
							}
							
							let lastMessagePrefixTextTmp = (fromAddressFriend ?? "")
							
							DispatchQueue.main.async {
								if let index = self.conversationsList.firstIndex(where: { $0.chatRoom === conversationModel.chatRoom }) {
									conversationModel.lastMessagePrefixText = lastMessagePrefixTextTmp
									self.conversationsList[index].lastMessagePrefixText = lastMessagePrefixTextTmp
								} else {
									conversationModel.lastMessagePrefixText = lastMessagePrefixTextTmp
								}
							}
						}
					} else if !conversationModel.isGroup, let firstParticipantAddress = participantsAddress.first, firstParticipantAddress.contains(contactAddress) {
						DispatchQueue.main.async {
							if let index = self.conversationsList.firstIndex(where: { $0.chatRoom === conversationModel.chatRoom }) {
								conversationModel.avatarModel = contactAvatarModel
								conversationModel.subject = contactAvatarModel.name
								self.conversationsList[index].avatarModel = contactAvatarModel
							} else {
								conversationModel.avatarModel = contactAvatarModel
								conversationModel.subject = contactAvatarModel.name
							}
						}
					}
				}
			}
		}
	}
	
	func addConversationDelegate() {
		coreContext.doOnCoreQueue { core in
			self.coreConversationDelegate = CoreDelegateStub(
				onMessagesReceived: { (core: Core, chatRoom: ChatRoom, _: [ChatMessage]) in
					if let defaultAddress = core.defaultAccount?.params?.identityAddress,
					   let localAddress = chatRoom.localAddress,
					   defaultAddress.weakEqual(address2: localAddress) {
						let idTmp = LinphoneUtils.getChatRoomId(room: chatRoom)
						let model = ConversationModel(chatRoom: chatRoom)
						model.getContentTextMessage(chatRoom: chatRoom)
						let replaced = self.replacedConferenceOneToOnes(by: chatRoom, core: core)
						DispatchQueue.main.async {
							if !replaced.isEmpty {
								self.conversationsList.removeAll { replaced.contains($0.id) }
							}
							if let index = self.conversationsList.firstIndex(where: { $0.id == idTmp }) {
								self.conversationsList.remove(at: index)
							}
							self.conversationsList.insert(model, at: 0)
						}
						SharedMainViewModel.shared.updateUnreadMessagesCount()
					}
				}, onMessageSent: { (_: Core, chatRoom: ChatRoom, _: ChatMessage) in
					if let defaultAddress = core.defaultAccount?.params?.identityAddress,
					   let localAddress = chatRoom.localAddress,
					   defaultAddress.weakEqual(address2: localAddress) {
						let idTmp = LinphoneUtils.getChatRoomId(room: chatRoom)
						let model = ConversationModel(chatRoom: chatRoom)
						model.getContentTextMessage(chatRoom: chatRoom)
						model.chatMessageRemoveDelegate()
						let replaced = self.replacedConferenceOneToOnes(by: chatRoom, core: core)
						DispatchQueue.main.async {
							if !replaced.isEmpty {
								self.conversationsList.removeAll { replaced.contains($0.id) }
							}
							if let index = self.conversationsList.firstIndex(where: { $0.id == idTmp }) {
								self.conversationsList[index].chatMessageRemoveDelegate()
								self.conversationsList.remove(at: index)
							}
							self.conversationsList.insert(model, at: 0)
						}
						SharedMainViewModel.shared.updateUnreadMessagesCount()
					}
				}, onChatRoomRead: { (_: Core, chatRoom: ChatRoom) in
					let idTmp = LinphoneUtils.getChatRoomId(room: chatRoom)
					let model = ConversationModel(chatRoom: chatRoom)
					model.getContentTextMessage(chatRoom: chatRoom)
					DispatchQueue.main.async {
						if let index = self.conversationsList.firstIndex(where: { $0.id == idTmp }) {
							self.conversationsList.remove(at: index)
							self.conversationsList.insert(model, at: index)
						}
					}
					SharedMainViewModel.shared.updateUnreadMessagesCount()
				}, onChatRoomStateChanged: { (core: Core, chatroom: ChatRoom, state: ChatRoom.State) in
					// Log.info("[ConversationsListViewModel] Conversation [${LinphoneUtils.getChatRoomId(chatRoom)}] state changed [$state]")
					if let defaultAddress = core.defaultAccount?.params?.identityAddress,
					   let localAddress = chatroom.localAddress,
					   defaultAddress.weakEqual(address2: localAddress) {
						if core.globalState == .On {
							switch state {
							case .Created:
								self.addChatRoom(chatRoom: chatroom, core: core)
							case .Deleted:
								self.removeChatRoom(chatRoom: chatroom)
								SharedMainViewModel.shared.updateUnreadMessagesCount()
							default:
								break
							}
						}
					}
				}, onMessageRetracted: { (_: Core, chatRoom: ChatRoom, _: ChatMessage) in
					let idTmp = LinphoneUtils.getChatRoomId(room: chatRoom)
					DispatchQueue.main.async {
						if let model = self.conversationsList.first(where: { $0.id == idTmp }) {
							self.coreContext.doOnCoreQueue { _ in
								model.getContentTextMessage(chatRoom: chatRoom)
							}
						}
					}
					SharedMainViewModel.shared.updateUnreadMessagesCount()
				}
			)
			core.addDelegate(delegate: self.coreConversationDelegate!)
		}
	}
	
	private func addChatRoom(chatRoom: ChatRoom, core: Core) {
		let identifier = chatRoom.identifier
		let roomId = LinphoneUtils.getChatRoomId(room: chatRoom)
		let chatRoomAccount = chatRoom.account
		let defaultAccount = core.defaultAccount ?? core.accountList.first
		
		if defaultAccount == nil || chatRoomAccount == nil { //} || chatRoomAccount != defaultAccount {
			Log.warn(
				"\(ConversationsListViewModel.TAG) Chat room with identifier \(identifier ?? "Identifier error") was created but not displaying it because it doesn't belong to currently default account"
			)
			return
		}
		
		let hideEmptyChatRooms = core.config == nil ? true : core.config!.getBool(section: "misc", key: "hide_empty_chat_rooms", defaultValue: true)
		// Hide empty chat rooms only applies to 1-1 conversations
		if (hideEmptyChatRooms && !LinphoneUtils.isChatRoomAGroup(chatRoom: chatRoom) && chatRoom.lastMessageInHistory == nil) {
			Log.warn("\(ConversationsListViewModel.TAG) Chat room with identifier \(identifier ?? "Identifier error") is empty, not adding it to match Core setting")
			return
		}

		// Build ConversationModel on the core queue so liblinphone objects are never touched on main (#48)
		let model = ConversationModel(chatRoom: chatRoom)
		let replaced = replacedConferenceOneToOnes(by: chatRoom, core: core)
		
		DispatchQueue.main.async {
			if !replaced.isEmpty {
				self.conversationsList.removeAll { replaced.contains($0.id) }
			}
			if self.conversationsList.contains(where: { $0.id == roomId }) {
				Log.warn("\(ConversationsListViewModel.TAG) Created chat room with identifier \(identifier ?? "Identifier error") is already in the list, skipping")
				return
			}
			
			let activeFilter = self.currentFilter
			if !activeFilter.isEmpty {
				// Rebuild filtered list on the core queue instead of calling filterChatRooms on main (#48)
				self.filterConversations(filter: activeFilter)
				return
			}
			
			var newList: [ConversationModel] = [model]
			newList.append(contentsOf: self.conversationsList)
			Log.info("\(ConversationsListViewModel.TAG) Adding chat room with identifier \(identifier ?? "Identifier error") to list")
			
			self.conversationsList = newList
		}
	}

	/// The 1-1 conversations on the conference server a PBX conversation replaces: they leave the list once it shows.
	/// Core queue.
	private func replacedConferenceOneToOnes(by chatRoom: ChatRoom, core: Core) -> Set<String> {
		guard chatRoom.hasCapability(mask: ChatRoom.Capabilities.Basic.rawValue) else { return [] }
		var replaced = Set<String>()
		for room in core.chatRooms where LinphoneUtils.isOneToOneOnConferenceServer(room) {
			if let pbx = LinphoneUtils.pbxConversation(for: room, core: core, create: false), pbx.getCobject == chatRoom.getCobject {
				replaced.insert(LinphoneUtils.getChatRoomId(room: room))
			}
		}
		return replaced
	}

	private func removeChatRoom(chatRoom: ChatRoom) {
		let identifier = chatRoom.identifier
		let roomId = LinphoneUtils.getChatRoomId(room: chatRoom)
		DispatchQueue.main.async {
			let currentList = self.conversationsList
			let foundIndex = currentList.firstIndex(where: { $0.id == roomId })
			if foundIndex != nil {
				var newList: [ConversationModel] = []
				newList.append(contentsOf: currentList)
				newList.remove(at: foundIndex!)
				Log.info("\(ConversationsListViewModel.TAG) Removing chat room with identifier \(identifier ?? "Identifier error") from list")
				
				self.conversationsList = newList
			} else {
				Log.warn(
					"\(ConversationsListViewModel.TAG) Failed to find item in list matching deleted chat room identifier \(identifier ?? "Identifier error")"
				)
			}
		}
	}
	
	func reorderChatRooms() {
		Log.info("[ConversationsListViewModel] Re-ordering conversations")
		var sortedList: [ConversationModel] = []
		sortedList.append(contentsOf: conversationsList)
		
		DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
			self.conversationsList = sortedList.sorted { $0.lastUpdateTime > $1.lastUpdateTime }
		}
		
        SharedMainViewModel.shared.updateUnreadMessagesCount()
	}
	
	func getContentTextMessage(message: ChatMessage, completion: @escaping (String) -> Void) {
		contactsManager.getFriendWithAddressInCoreQueue(address: message.fromAddress) { friendResult in
			var fromAddressFriend = message.fromAddress != nil
			? friendResult?.name ?? nil
			: nil
			
			if !message.isOutgoing && message.chatRoom != nil && !message.chatRoom!.hasCapability(mask: ChatRoom.Capabilities.OneToOne.rawValue) {
				if fromAddressFriend == nil {
					if message.fromAddress!.displayName != nil {
						fromAddressFriend = message.fromAddress!.displayName! + ": "
					} else if message.fromAddress!.username != nil {
						fromAddressFriend = message.fromAddress!.username! + ": "
					} else {
						fromAddressFriend = LinphoneUtils.stripSipScheme(message.fromAddress!.asStringUriOnly()) + ": "
					}
				} else {
					fromAddressFriend! += ": "
				}
				
			} else {
				fromAddressFriend = nil
			}
			
			completion(
				(fromAddressFriend ?? "") + (message.contents.first(where: {$0.isText == true})?.utf8Text ?? (message.contents.first(where: {$0.isFile == true || $0.isFileTransfer == true})?.name ?? ""))
			)
		}
	}
	
	func getCallTime(startDate: time_t) -> String {
		let timeInterval = TimeInterval(startDate)
		
		let myNSDate = Date(timeIntervalSince1970: timeInterval)
		
		if Calendar.current.isDateInToday(myNSDate) {
			return CachedDateFormatter.string(from: myNSDate, format: Locale.current.identifier == "fr_FR" ? "HH:mm" : "h:mm a")
		} else if Calendar.current.isDateInYesterday(myNSDate) {
			return "Yesterday"
		} else if Calendar.current.isDate(myNSDate, equalTo: .now, toGranularity: .year) {
			return CachedDateFormatter.string(from: myNSDate, format: Locale.current.identifier == "fr_FR" ? "dd/MM" : "MM/dd")
		} else {
			return CachedDateFormatter.string(from: myNSDate, format: Locale.current.identifier == "fr_FR" ? "dd/MM/yy" : "MM/dd/yy")
		}
	}
	
	func refreshContactAvatarModel() {
		conversationsList.forEach { conversationModel in
			conversationModel.refreshAvatarModel()
		}
		
		reorderChatRooms()
	}
	
	func markAsReadSelectedConversation() {
		coreContext.doOnCoreQueue { core in
			let unreadMessagesCount = self.selectedConversation!.chatRoom.unreadMessagesCount
			
			if unreadMessagesCount > 0 {
				PhoneReadNotices.markAsRead(core: core, room: self.selectedConversation!.chatRoom)
				SharedMainViewModel.shared.updateUnreadMessagesCount()
                DispatchQueue.main.async {
                    self.selectedConversation!.unreadMessagesCount = 0
                }
			}
		}
	}
	
	func filterConversations(filter: String) {
		currentFilter = filter
		coreContext.doOnCoreQueue { core in
			self.builtInCoreStart = self.coreContext.coreStartCount
			self.listBuildGeneration += 1
			if let account = core.defaultAccount {
				let conversationsListTmp = LinphoneUtils.withoutReplacedConferenceOneToOne(account.filterChatRooms(filter: filter), core: core)
				var conversationsTmp: [ConversationModel] = []
				conversationsListTmp.forEach { chatRoom in
					let model = ConversationModel(chatRoom: chatRoom)
					conversationsTmp.append(model)
				}
				
				DispatchQueue.main.async {
					self.conversationsList = conversationsTmp
				}
			}
		}
	}
	
	func resetFilterConversations() {
		currentFilter = ""
		filterConversations(filter: "")
	}
	
	func getChatRoomWithStringAddress(stringAddr: String) {
		CoreContext.shared.doOnCoreQueue { core in
			do {
				let stringAddrCleaned = stringAddr.components(separatedBy: ";gr=")
				let address = try Factory.Instance.createAddress(addr: stringAddrCleaned[0])
				if let dispChatRoom = self.conversationsList.first(where: {$0.chatRoom.peerAddress != nil && $0.chatRoom.peerAddress!.equal(address2: address)}) {
					if self.sharedMainViewModel.displayedConversation != nil {
						if dispChatRoom.id != self.sharedMainViewModel.displayedConversation!.id {
							self.changeDisplayedChatRoomWithoutCore(core: core, conversationModel: dispChatRoom)
						}
					} else {
						self.changeDisplayedChatRoomWithoutCore(core: core, conversationModel: dispChatRoom)
					}
				}
			} catch {
			}
		}
	}
	
	func changeDisplayedChatRoomWithoutCore(core: Core, conversationModel: ConversationModel) {
		if let found = core.searchChatRoomByIdentifier(identifier: conversationModel.id) {
			// a 1-1 conversation on the conference server reaches nobody: its PBX conversation opens instead
			let newChatRoom = LinphoneUtils.pbxConversation(for: found, core: core, create: true) ?? found
			// Rebuild the conversation model from the freshly searched chat room:
			// after a core stop/start (background/foreground) the given model's
			// ChatRoom reference is dead and would yield an empty history.
			let freshConversation = ConversationModel(chatRoom: newChatRoom)
			if self.sharedMainViewModel.displayedConversation == nil {
				DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
					withAnimation {
						self.sharedMainViewModel.displayedConversation = freshConversation
					}
				}
			} else {
				DispatchQueue.main.async {
					self.sharedMainViewModel.displayedConversation = nil
					DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
						withAnimation {
							self.sharedMainViewModel.displayedConversation = freshConversation
						}
					}
				}
			}
		} else {
			Log.warn("\(ConversationsListViewModel.TAG) changeDisplayedChatRoom: no chat room found for identifier \(conversationModel.id)")
		}
	}
	
	func changeDisplayedChatRoom(conversationModel: ConversationModel) {
		CoreContext.shared.doOnCoreQueue { core in
			if let found = core.searchChatRoomByIdentifier(identifier: conversationModel.id) {
				// a 1-1 conversation on the conference server reaches nobody: its PBX conversation opens instead
				let newChatRoom = LinphoneUtils.pbxConversation(for: found, core: core, create: true) ?? found
				// Rebuild the conversation model from the freshly searched chat room:
				// after a core stop/start (background/foreground) the given model's
				// ChatRoom reference is dead and would yield an empty history.
				let freshConversation = ConversationModel(chatRoom: newChatRoom)
				if self.sharedMainViewModel.displayedConversation == nil {
					DispatchQueue.main.async {
						withAnimation {
							self.sharedMainViewModel.displayedConversation = freshConversation
						}
					}
				} else {
					DispatchQueue.main.async {
						self.sharedMainViewModel.displayedConversation = nil
						DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
							withAnimation {
								self.sharedMainViewModel.displayedConversation = freshConversation
							}
						}
					}
				}
			} else {
				Log.warn("\(ConversationsListViewModel.TAG) changeDisplayedChatRoom: no chat room found for identifier \(conversationModel.id)")
			}
		}
	}
	
	func createOneToOneChatRoomWith(remote: Address) {
		CoreContext.shared.doOnCoreQueue { core in
			let account = core.defaultAccount
			if account == nil {
				Log.error(
					"\(ConversationsListViewModel.TAG) No default account found, can't create conversation with \(remote.asStringUriOnly())"
				)
				return
			}
			
			DispatchQueue.main.async {
				self.sharedMainViewModel.operationInProgress = true
			}
			
			do {
				guard let params = LinphoneUtils.getChatRoomParamsForOneToOneConversationWithAddress(address: remote) else {
					Log.error(
						"\(ConversationsListViewModel.TAG) Account is in secure mode, can't chat with SIP address of different domain \(remote.asStringUriOnly())"
					)
					
					DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
						self.sharedMainViewModel.operationInProgress = false
						ToastViewModel.shared.show("Failed_to_create_conversation_error")
					}
					return
				}
				
				let participants = [LinphoneUtils.getChatPeerAddress(address: remote)]
				let localAddress = account?.params?.identityAddress
				let existingChatRoom = LinphoneUtils.searchOneToOneChatRoom(core: core, params: params, localAddress: localAddress, participants: participants)
				if existingChatRoom == nil {
					Log.info(
						"\(ConversationsListViewModel.TAG) No existing 1-1 conversation between local account \(localAddress?.asStringUriOnly() ?? "") and remote \(remote.asStringUriOnly()) was found for given parameters, let's create it"
					)
					
					do {
						let chatRoom = try core.createChatRoom(params: params, participants: participants)
						if params.chatParams?.backend == ChatRoom.Backend.FlexisipChat {
							let state = chatRoom.state
							if state == ChatRoom.State.Created {
								let chatRoomId = LinphoneUtils.getConversationId(chatRoom: chatRoom)
								Log.info("\(ConversationsListViewModel.TAG) 1-1 conversation \(chatRoomId) has been created")
								
								let model = ConversationModel(chatRoom: chatRoom)
								DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
									self.displayedConversation = model
									self.sharedMainViewModel.operationInProgress = false
								}
							} else {
								Log.info("\(ConversationsListViewModel.TAG) Conversation isn't in Created state yet (state is \(state)), wait for it")
								self.chatRoomAddDelegate(core: core, chatRoom: chatRoom)
							}
						} else {
							let chatRoomId = LinphoneUtils.getConversationId(chatRoom: chatRoom)
							Log.info("\(ConversationsListViewModel.TAG) Conversation successfully created \(chatRoomId)")
							
							let model = ConversationModel(chatRoom: chatRoom)
							DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
								self.displayedConversation = model
								self.sharedMainViewModel.operationInProgress = false
							}
						}
					} catch {
						Log.error("\(ConversationsListViewModel.TAG) Failed to create 1-1 conversation with \(remote.asStringUriOnly())")
						DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
							self.sharedMainViewModel.operationInProgress = false
							ToastViewModel.shared.show("Failed_to_create_conversation_error")
						}
					}
				} else {
					Log.warn(
						"\(ConversationsListViewModel.TAG) A 1-1 conversation between local account \(localAddress?.asStringUriOnly() ?? "") and remote \(remote.asStringUriOnly()) for given parameters already exists!"
					)
					let model = ConversationModel(chatRoom: existingChatRoom!)
					DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
						self.displayedConversation = model
						self.sharedMainViewModel.operationInProgress = false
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
			if state == ChatRoom.State.CreationFailed {
				Log.error("\(StartConversationViewModel.TAG) Conversation \(chatRoomId) creation has failed!")
				if let chatRoomDelegate = self.chatRoomDelegate {
					chatRoom.removeDelegate(delegate: chatRoomDelegate)
				}
				self.chatRoomDelegate = nil
				DispatchQueue.main.async {
					self.sharedMainViewModel.operationInProgress = false
					ToastViewModel.shared.show("Failed_to_create_conversation_error")
				}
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
				
				let model = ConversationModel(chatRoom: chatRoom)
				DispatchQueue.main.async {
					self.displayedConversation = model
					self.sharedMainViewModel.operationInProgress = false
				}
			} else if state == ChatRoom.State.CreationFailed {
				Log.error("\(StartConversationViewModel.TAG) Conversation \(id) creation has failed!")
				if let chatRoomDelegate = self.chatRoomDelegate {
					chatRoom.removeDelegate(delegate: chatRoomDelegate)
				}
				self.chatRoomDelegate = nil
				DispatchQueue.main.async {
					self.sharedMainViewModel.operationInProgress = false
					ToastViewModel.shared.show("Failed_to_create_conversation_error")
				}
			}
		})
		chatRoom.addDelegate(delegate: self.chatRoomDelegate!)
	}
	
	func removeParticipant() {
		if self.sharedMainViewModel.displayedConversation != nil && !SharedMainViewModel.shared.participantAddressToRemove.isEmpty {
			coreContext.doOnCoreQueue { _ in
				if let participant = self.sharedMainViewModel.displayedConversation!.chatRoom.participants.first(where: {$0.address?.asStringUriOnly() == SharedMainViewModel.shared.participantAddressToRemove}) {
					self.sharedMainViewModel.displayedConversation!.chatRoom.removeParticipant(participant: participant)
				}
				
			}
		}
	}
}
// swiftlint:enable line_length
