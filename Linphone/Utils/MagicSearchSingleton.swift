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

final class MagicSearchSingleton: ObservableObject {
	
	static let shared = MagicSearchSingleton()
	private var coreContext = CoreContext.shared
	private var contactsManager = ContactsManager.shared
	
	var magicSearch: MagicSearch?
	
	/// Written on the main thread on every keystroke, and read wherever searchForContacts()
	/// is called from, which includes the core queue and the contacts store's queue.
	private let filterLock = NSLock()
	private var _currentFilter: String = ""
	var currentFilter: String {
		get {
			filterLock.lock()
			defer { filterLock.unlock() }
			return _currentFilter
		}
		set {
			filterLock.lock()
			defer { filterLock.unlock() }
			_currentFilter = newValue
		}
	}
	var previousFilter: String?
	/// The filter of the search in progress. Only read and written on the core queue:
	/// currentFilter is written on the main thread on every keystroke.
	private var activeFilter: String = ""
	/// activeFilter read as a phone number entry. Core queue.
	private var activeEntry: PhoneNumberEntry.Result = .unchanged
	
	var needUpdateLastSearchContacts = false
	
	private var limitSearchToLinphoneAccounts = true
	
	@Published var allContact = true
	
	var linphoneDomain = true
	
	var searchDelegate: MagicSearchDelegate?
    
    private var contactLoadedDebounceWorkItem: DispatchWorkItem?
    
    let nativeAddressBookFriendList = "Native address-book"
    let linphoneAddressBookFriendList = "Linphone address-book"
    let tempRemoteAddressBookFriendList = "TempRemoteDirectoryContacts address-book"
	
	@Published var isLoading = false
	
	func destroyMagicSearch() {
		magicSearch = nil
	}
	
	func recreateMagicSearch(core: Core) {
		self.refreshLinphoneDomain(core: core)
		
		self.magicSearch = try? core.createMagicSearch()
		self.searchRunning = false
		
		guard let magicSearch = self.magicSearch else {
			return
		}
		
		magicSearch.limitedSearch = false
		
		self.searchDelegate = MagicSearchDelegateStub(onSearchResultsReceived: { (magicSearch: MagicSearch) in
			print("[MagicSearchSingleton] [onSearchResultsReceived] Received search results")
			self.searchRunning = false
			self.lastSearchDone = CFAbsoluteTimeGetCurrent()
			// a newer filter was typed while this search ran: its results are stale, run the newest instead
			if let queued = self.queuedFilter {
				self.queuedFilter = nil
				if queued != self.activeFilter {
					coreQueue.async {
						self.coreContext.doOnCoreQueue { core in self.startSearch(core: core, filter: queued) }
					}
					return
				}
			}
			// The search changed after this one started and the search for it is already asked (every change of the
			// search asks for one), maybe still waiting for the core queue: these results would show the old list
			// under the new search
			if self.activeFilter != self.currentFilter {
				return
			}
			self.needUpdateLastSearchContacts = true
			
			var lastSearchFriend: [SearchResult] = []
			var lastSearchSuggestions: [SearchResult] = []
			// Keys of the local results already kept, instead of scanning the kept list for each result (quadratic
			// with thousands of results)
			var keptKeys = Set<String>()
			var keptFriends = Set<ObjectIdentifier>()
			// A directory entry is shown once, as itself (its own name, presence): not again as its local copy, and not
			// once per address or number. Without its entry in the results, the copy stands in.
			let results = magicSearch.lastSearch
			// Directory entries by id (vCard UID): the same entry may come from several directory lists, and as copies
			var directoryInResults = Set<OpaquePointer>()
			var directoryIdsInResults = Set<String>()
			for result in results where result.friend?.friendList?.type == .VCard4 {
				if let friend = result.friend {
					if let pointer = friend.getCobject { directoryInResults.insert(pointer) }
					directoryIdsInResults.insert(ContactsManager.directoryEntryId(friend))
				}
			}
			var keptDirectory = Set<OpaquePointer>()
			var keptDirectoryIds = Set<String>()
			var keptCopyIds = Set<String>()
			
			results.forEach { searchResult in
				if let friend = searchResult.friend, let original = self.contactsManager.directoryOriginal(of: friend),
				   let pointer = original.getCobject, directoryInResults.contains(pointer) {
					return
				}
				if let friend = searchResult.friend, let copyId = ContactsManager.directoryCopyId(friend),
				   directoryIdsInResults.contains(copyId) || !keptCopyIds.insert(copyId).inserted {
					return
				}
				if let friend = searchResult.friend, friend.friendList?.type == .VCard4, let pointer = friend.getCobject {
					if keptDirectory.contains(pointer) { return }
					// one row per entry id, whichever list it came from
					if !keptDirectoryIds.insert(ContactsManager.directoryEntryId(friend)).inserted { return }
					keptDirectory.insert(pointer)
				}
                    if let friend = searchResult.friend, (friend.friendList?.displayName == self.nativeAddressBookFriendList || friend.friendList?.displayName == self.linphoneAddressBookFriendList || friend.friendList?.displayName == self.tempRemoteAddressBookFriendList) {
					// Deduplicate per friend, not per address: distinct friends
					// may share the same SIP address and must all be visible.
					let friendId = ObjectIdentifier(friend)
					if let address = searchResult.address {
						// what weakEqual compares: user, domain and port (no parameters, no display name)
						let key = "\(friendId.hashValue)|a|\(address.username ?? "")@\(address.domain ?? ""):\(address.port)"
						if keptKeys.insert(key).inserted {
							keptFriends.insert(friendId)
							lastSearchFriend.append(searchResult)
						} else if let phoneNumber = searchResult.phoneNumber,
								  keptKeys.insert("\(friendId.hashValue)|p|\(phoneNumber)").inserted {
							keptFriends.insert(friendId)
							lastSearchFriend.append(searchResult)
						}
					} else if let phoneNumber = searchResult.phoneNumber {
						if keptKeys.insert("\(friendId.hashValue)|p|\(phoneNumber)").inserted {
							keptFriends.insert(friendId)
							lastSearchFriend.append(searchResult)
						}
					} else if keptFriends.insert(friendId).inserted {
						// Friend matching the filter but without any address or phone
						// number: keep it so it is still visible in the contacts list.
						lastSearchFriend.append(searchResult)
					}
				} else if searchResult.friend != nil && (searchResult.hasSourceFlag(source: .RemoteCardDAV) || searchResult.friend?.friendList?.type == .CardDAV || searchResult.friend?.friendList?.type == .VCard4 || searchResult.hasSourceFlag(source: .LdapServers)) {
					lastSearchFriend.append(searchResult)
				} else {
					lastSearchSuggestions.append(searchResult)
				}
			}
			
			// A suggestion for a contact listed above (its number or address) is that contact again, titled by number,
			// and the same number came once per source: keep one suggestion per address, none for a listed contact
			var listedKeys = Set<String>()
			for result in lastSearchFriend {
				guard let friend = result.friend else { continue }
				friend.phoneNumbers.forEach { listedKeys.insert("p|" + WireNumberCanonicalizer.canonicalWire($0)) }
				friend.addresses.forEach { listedKeys.insert("a|\($0.username ?? "")@\($0.domain ?? "")") }
			}
			var suggestedKeys = Set<String>()
			lastSearchSuggestions = lastSearchSuggestions.filter { result in
				if result.hasSourceFlag(source: .Request) { return true }
				guard let address = result.address else { return true }
				let user = address.username ?? ""
				let addressKey = "a|\(user)@\(address.domain ?? "")"
				if listedKeys.contains(addressKey) { return false }
				let wire = WireNumberCanonicalizer.canonicalWire(user)
				if wire.count >= 7, listedKeys.contains("p|" + wire) { return false }
				return suggestedKeys.insert(addressKey).inserted
			}
			
			lastSearchSuggestions.sort(by: {
				($0.address?.asStringUriOnly() ?? "") < ($1.address?.asStringUriOnly() ?? "")
			})
			
			if let defaultAccount = core.defaultAccount, let contactAddress = defaultAccount.params?.identityAddress {
				lastSearchSuggestions.removeAll {
					$0.address?.weakEqual(address2: contactAddress) ?? false
				}
			}
			
			// One row per number, in the PBX's form: the typed text comes back as +1XXXXXXXXXX while call logs and
			// conversations hold 1XXXXXXXXXX, which showed the same number twice. The typed row comes first and wins.
			var keptSuggestions: [SearchResult] = []
			var lastSearchSuggestionAddresses: [Address?] = []
			var keptNumberKeys = Set<String>()
			let ordered = lastSearchSuggestions.filter { $0.hasSourceFlag(source: .Request) }
				+ lastSearchSuggestions.filter { !$0.hasSourceFlag(source: .Request) }
			// Numbers found in the typed text ("call Dan (206) 715-5700 thx", "tel:...", several numbers): one row each in
			// place of the text as typed. A text refused as a number keeps its row for calls, texting screens hide it.
			let entry = self.activeEntry
			var entryNumbers: [Address] = []
			if case .numbers(let numbers) = entry {
				entryNumbers = numbers.compactMap { number in
					LinphoneUtils.interpretUrl(core: core, url: number).map { LinphoneUtils.pbxNumberAddress(address: $0) }
				}
			}
			var rejectIndex: Int?
			for searchResult in ordered {
				if searchResult.hasSourceFlag(source: .Request), !entryNumbers.isEmpty {
					for number in entryNumbers {
						let key = "\(number.username ?? "")@\(number.domain?.lowercased() ?? "")"
						guard keptNumberKeys.insert(key).inserted else { continue }
						keptSuggestions.append(searchResult)
						lastSearchSuggestionAddresses.append(number)
					}
					continue
				}
				var address = searchResult.address
				if searchResult.hasSourceFlag(source: .Request),
				   let typed = LinphoneUtils.interpretUrl(core: core, url: self.activeFilter) {
					address = typed
				}
				if searchResult.hasSourceFlag(source: .Request), case .reject = entry, rejectIndex == nil {
					rejectIndex = keptSuggestions.count
				}
				if let found = address {
					address = LinphoneUtils.pbxNumberAddress(address: found)
				}
				if let address {
					// sip: and sips: forms of one number are one row as well
					let key = "\(address.username ?? "")@\(address.domain?.lowercased() ?? "")"
					guard keptNumberKeys.insert(key).inserted else { continue }
				}
				keptSuggestions.append(searchResult)
				lastSearchSuggestionAddresses.append(address)
			}
			lastSearchSuggestions = keptSuggestions

			var sortedLastSearch = lastSearchFriend.sorted {
				let name1 = $0.friend?.name?.lowercased()
					.folding(options: .diacriticInsensitive, locale: .current) ?? ""
				let name2 = $1.friend?.name?.lowercased()
					.folding(options: .diacriticInsensitive, locale: .current) ?? ""
				return name1 < name2
			}
			// A number typed: rows for the 50 first results only, contacts first, then the numbers from history (the
			// typed number itself always kept). The SDK's own limit cut its sorted list, where history numbers come
			// before the contacts.
			if MagicSearchSingleton.isDigitsFilter(self.activeFilter) {
				let limit = Int(MagicSearchSingleton.digitsSearchLimit)
				sortedLastSearch = Array(sortedLastSearch.prefix(limit))
				let room = max(1, limit - sortedLastSearch.count)
				lastSearchSuggestions = Array(lastSearchSuggestions.prefix(room))
				lastSearchSuggestionAddresses = Array(lastSearchSuggestionAddresses.prefix(room))
			}
			
			var addedAvatarListModel: [ContactAvatarModel] = []
			sortedLastSearch.forEach { searchResult in
				if searchResult.friend != nil {
                        if (searchResult.friend?.friendList?.displayName == self.nativeAddressBookFriendList || searchResult.friend?.friendList?.displayName == self.linphoneAddressBookFriendList || searchResult.friend?.friendList?.displayName == self.tempRemoteAddressBookFriendList) {
                            addedAvatarListModel.append(
                                ContactAvatarModel(
                                    friend: searchResult.friend!,
                                    name: searchResult.friend?.name ?? "",
                                    address: searchResult.friend?.address?.clone()?.asStringUriOnly() ?? "",
                                    withPresence: true
                                )
                            )
					} else if searchResult.hasSourceFlag(source: .RemoteCardDAV) || searchResult.friend?.friendList?.type == .CardDAV || searchResult.friend?.friendList?.type == .VCard4 {
						addedAvatarListModel.append(
							ContactAvatarModel(
								friend: searchResult.friend!,
								name: searchResult.friend?.name ?? "",
								address: searchResult.friend?.address?.clone()?.asStringUriOnly() ?? "",
								withPresence: true
							)
						)
					} else if searchResult.hasSourceFlag(source: .LdapServers) {
						addedAvatarListModel.append(
							ContactAvatarModel(
								friend: searchResult.friend!,
								name: searchResult.friend?.name ?? "",
								address: searchResult.friend?.address?.clone()?.asStringUriOnly() ?? "",
								withPresence: false
							)
						)
					}
				}
			}
			
			self.contactsManager.avatarListModel.forEach { contactAvatarModel in
				contactAvatarModel.removeFriendDelegate()
			}
                
			var rejectMessage: String?
			if case .reject(let reject) = entry {
				rejectMessage = PhoneNumberEntry.message(for: reject)
			}
			if let index = rejectIndex, index >= lastSearchSuggestions.count {
				rejectIndex = nil
			}
                self.updateContacts(sortedLastSearch: sortedLastSearch, lastSearchSuggestions: lastSearchSuggestions, lastSearchSuggestionAddresses: lastSearchSuggestionAddresses, addedAvatarListModel: addedAvatarListModel,
								typedEntry: (rejectMessage, rejectIndex, entryNumbers.count > 1 ? entryNumbers : []))
		})
		
		magicSearch.addDelegate(delegate: self.searchDelegate!)
	}

	private init() {
		allContact = AppServices.corePreferences.contactsFilter == ""
		coreContext.doOnCoreQueue { core in
			self.recreateMagicSearch(core: core)
		}
	}
	
	private func computeLinphoneDomain(core: Core) -> Bool {
		guard let accountDomain = core.defaultAccount?.params?.domain, !accountDomain.isEmpty else { return false }
		return accountDomain == AppServices.corePreferences.defaultDomain
	}
	
	// The filter must be resolved against the current default account.
	// The persisted value may have been saved while logged on another account
	// (e.g. "sip.linphone.org" from a sip.linphone.org account), in which case
	// it must not hide every contact of the account now in use.
	private func filterDomain(core: Core) -> String {
		guard !allContact else { return "" }
		
		let storedFilter = AppServices.corePreferences.contactsFilter
		if storedFilter.isEmpty { return "" }
		// Restricted mode always follows the current default account,
		// whichever account it was toggled on: "Linphone contacts only"
		// when logged on the default domain, "SIP contacts only" otherwise.
		// AN: outside the Linphone domain, restricted mode shows the current account's
		// own domain (the PBX directory) rather than every SIP contact.
		let accountDomain = core.defaultAccount?.params?.domain ?? ""
		// "sip.linphone.org" is the upstream linphonerc-default value: on a fresh install it would hide the whole PBX
		// directory, so it counts as restricted mode too.
		if storedFilter == "*" || storedFilter == "sip.linphone.org" || storedFilter == AppServices.corePreferences.defaultDomain
			|| storedFilter == accountDomain {
			if computeLinphoneDomain(core: core) { return AppServices.corePreferences.defaultDomain }
			return accountDomain.isEmpty ? "*" : accountDomain
		}
		return storedFilter
	}
	
	func refreshLinphoneDomain(core: Core) {
		self.linphoneDomain = computeLinphoneDomain(core: core)
	}
	
	func changeAllContact(allContactBool: Bool) {
		allContact = allContactBool
		AppServices.corePreferences.contactsFilter = allContactBool ? "" : (linphoneDomain ? AppServices.corePreferences.defaultDomain : "*")
	}
    
    func updateContacts(
        sortedLastSearch: [SearchResult],
        lastSearchSuggestions: [SearchResult],
        lastSearchSuggestionAddresses: [Address?],
        addedAvatarListModel: [ContactAvatarModel],
        typedEntry: (rejectMessage: String?, rejectIndex: Int?, numbers: [Address]) = (nil, nil, [])
    ) {
        DispatchQueue.main.async {
			self.contactsManager.typedEntryRejectMessage = typedEntry.rejectMessage
			self.contactsManager.typedEntryRejectIndex = typedEntry.rejectIndex
			self.contactsManager.typedEntryNumbers = typedEntry.numbers

			if SharedMainViewModel.shared.displayedFriend != nil {
				if let avatarModel = addedAvatarListModel.first(where: { $0.address == SharedMainViewModel.shared.displayedFriend?.address }) {
					SharedMainViewModel.shared.displayedFriend = avatarModel
				}
			}
			
            self.contactsManager.lastSearch = sortedLastSearch
            self.contactsManager.lastSearchSuggestionAddresses = lastSearchSuggestionAddresses
            self.contactsManager.lastSearchSuggestions = lastSearchSuggestions
            
            self.contactsManager.avatarListModel.removeAll()
            self.contactsManager.avatarListModel += addedAvatarListModel

            // Cancel previous debounce task
            self.contactLoadedDebounceWorkItem?.cancel()

            // Schedule new debounce task
            let workItem = DispatchWorkItem {
                NotificationCenter.default.post(name: NSNotification.Name("ContactLoaded"), object: nil)
            }
			
			self.isLoading = false

            self.contactLoadedDebounceWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: workItem)
        }
    }
	
	// Core queue only: coalescing of refreshes, see searchForContacts()
	private var searchRunning = false
	private var searchStarted: CFAbsoluteTime = 0
	private var lastSearchDone: CFAbsoluteTime = 0
	private var refreshScheduled = false
	private static let refreshInterval: CFAbsoluteTime = 1.0
	
	/// Typing: the first character searches at once, the next ones typed within `typingWindow` of the previous
	/// wait `typingDebounce` for the next key (the latest filter wins). One search at a time: a filter asked while one
	/// runs is queued and replaces its results. Core queue.
	private static let typingDebounce: TimeInterval = 0.150
	private static let typingWindow: CFAbsoluteTime = 0.5
	/// A search running longer than this is taken as lost (no results callback) and no longer holds others back
	private static let searchStuck: CFAbsoluteTime = 5
	/// A number typed (keypad): rows for 50 results, not the whole directory and history
	static let digitsSearchLimit: UInt = 50
	private var lastAskAt: CFAbsoluteTime = 0
	private var debounceGeneration = 0
	private var queuedFilter: String?

	static func isDigitsFilter(_ filter: String) -> Bool {
		return !filter.isEmpty && filter.allSatisfy { "0123456789+*#".contains($0) }
	}

	/// The list shown is for another search and the new one may wait for the core queue (busy for seconds importing a
	/// large address book at start): empty the list and show the loading indicator until its results. Main thread.
	func showSearchPending() {
		isLoading = true
		contactsManager.typedEntryRejectMessage = nil
		contactsManager.typedEntryRejectIndex = nil
		contactsManager.typedEntryNumbers = []
		contactsManager.lastSearch = []
		contactsManager.lastSearchSuggestionAddresses = []
		contactsManager.lastSearchSuggestions = []
		contactsManager.avatarListModel.removeAll()
	}
	
	func searchForContacts() {
		let filter = self.currentFilter
		coreContext.doOnCoreQueue { core in
			if self.previousFilter != filter && self.queuedFilter != filter {
				let now = CFAbsoluteTimeGetCurrent()
				let typing = !filter.isEmpty && now - self.lastAskAt < MagicSearchSingleton.typingWindow
				self.lastAskAt = now
				self.debounceGeneration += 1
				if typing {
					let generation = self.debounceGeneration
					coreQueue.asyncAfter(deadline: .now() + MagicSearchSingleton.typingDebounce) {
						guard generation == self.debounceGeneration else { return }
						self.coreContext.doOnCoreQueue { core in self.startSearch(core: core, filter: filter) }
					}
					return
				}
			}
			// A refresh of the list shown (same filter: contacts, directory, presence or history changed) is a full
			// search plus a model per result, up to a second of core queue with a large directory, and several come
			// together after an import or a foreground. Run at most one per second, plus one later that shows the
			// newest data. A new filter (typing) still searches at once.
			if let previous = self.previousFilter, previous == filter {
				let now = CFAbsoluteTimeGetCurrent()
				let running = self.searchRunning && now - self.searchStarted < 10
				let wait = self.lastSearchDone + MagicSearchSingleton.refreshInterval - now
				if running || wait > 0 {
					if !self.refreshScheduled {
						self.refreshScheduled = true
						coreQueue.asyncAfter(deadline: .now() + (running ? MagicSearchSingleton.refreshInterval : wait)) {
							self.refreshScheduled = false
							self.searchForContacts()
						}
					}
					return
				}
			}
			
			self.startSearch(core: core, filter: filter)
		}
	}

	/// Core queue.
	private func startSearch(core: Core, filter: String) {
		if self.searchRunning && CFAbsoluteTimeGetCurrent() - self.searchStarted < MagicSearchSingleton.searchStuck {
			self.queuedFilter = filter
			return
		}
		self.queuedFilter = nil
		DispatchQueue.main.async {
			self.isLoading = true
		}
		
		var needResetCache = false
		
		if let oldFilter = self.previousFilter {
			if oldFilter.count > filter.count || oldFilter != filter {
				needResetCache = true
			}
		}
		
		self.previousFilter = filter
		self.activeFilter = filter
		self.activeEntry = PhoneNumberEntry.parse(filter)
		// "call Dan (206) 715-5700 thx" matches no contact and no history as typed: search for its number instead
		var sdkFilter = filter
		if case .numbers(let numbers) = self.activeEntry, !MagicSearchSingleton.isDigitsFilter(filter), let first = numbers.first {
			sdkFilter = String(first.dropFirst())
		}
		
		guard let magicSearch = self.magicSearch else {
			return
		}
		
		if needResetCache {
			magicSearch.resetSearchCache()
		}
		
		self.searchRunning = true
		self.searchStarted = CFAbsoluteTimeGetCurrent()
		magicSearch.getContactsListAsync(
			filter: sdkFilter,
			domain: self.filterDomain(core: core),
			sourceFlags: MagicSearch.Source.All.rawValue, //MagicSearch.Source.Friends.rawValue | MagicSearch.Source.LdapServers.rawValue | MagicSearch.Source.RemoteCardDAV.rawValue,
			aggregation: MagicSearch.Aggregation.Friend
		)
	}
}
