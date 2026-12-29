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

// swiftlint:disable line_length
// swiftlint:disable function_parameter_count

import linphonesw
import Contacts
import SwiftUI
import ContactsUI
import Combine
import CryptoKit

final class ContactsManager: ObservableObject {
	
	static let TAG = "[ContactsManager]"
	
	static let shared = ContactsManager()
	
	private var coreContext = CoreContext.shared
	
	private let nativeAddressBookFriendList = "Native address-book"
	let linphoneAddressBookFriendList = "Linphone address-book"
    let tempRemoteAddressBookFriendList = "TempRemoteDirectoryContacts address-book"
	
	var friendList: FriendList?
	var linphoneFriendList: FriendList?
	
	/// The device address book is read on its own queue, not on the core queue: reading 5,000 contacts held every
	/// other core queue task (sending, opening a conversation, searching) for about 10 s. Each fetchContacts takes
	/// a new generation in the core queue block that empties the native list; the friends of an older import are
	/// added only while it is still the current one, so two fetches close together cannot add a contact twice.
	private let nativeImportQueue = DispatchQueue(label: "com.acceleratenetworks.contacts.import", qos: .utility)
	/// Core queue only
	private var nativeImportGeneration = 0
	/// The latest generation, for the import queue to stop reading an import that is no longer current
	private let nativeImportLock = NSLock()
	private var nativeImportLatest = 0
	/// Friends written and added per core queue block
	private static let nativeImportChunk = 200
    var tempRemoteFriendList: FriendList?
	
	@Published var lastSearch: [SearchResult] = []
	@Published var lastSearchSuggestions: [SearchResult] = []
	@Published var lastSearchSuggestionAddresses: [Address?] = []

	/// Use instead of lastSearchSuggestions[index].address, which for the typed-input row is liblinphone's dial-plan form.
	func suggestionAddress(_ index: Int) -> Address? {
		if index < lastSearchSuggestionAddresses.count {
			return lastSearchSuggestionAddresses[index]
		}
		return index < lastSearchSuggestions.count ? lastSearchSuggestions[index].address : nil
	}

	/// The typed text was refused as a number to text ("555-1234": "Add the area code"): the message to show, and the
	/// row of the suggestions that holds the text as typed, which texting screens leave out. Call screens keep it.
	@Published var typedEntryRejectMessage: String?
	@Published var typedEntryRejectIndex: Int?
	/// The numbers found in the typed text when there are several (one suggestion each): one group can start with them.
	@Published var typedEntryNumbers: [Address] = []

	/// A suggestion row to show on a texting screen: not the typed text when it was refused.
	func showsSuggestionForTexting(_ index: Int) -> Bool {
		return typedEntryRejectIndex != index
	}
	@Published var avatarListModel: [ContactAvatarModel] = [] {
		didSet {
			setupSubscriptions()
			rebuildAvatarIndex()
			avatarSectionLetters = ContactsManager.sectionLetters(names: avatarListModel.map { $0.name })
		}
	}
	
	/// For each row of avatarListModel, the letter that starts its section ("" inside a section), worked out once
	/// per list update and not by every row (lists of thousands of contacts)
	private(set) var avatarSectionLetters: [String] = []
	
	/// The section letter of each name in a sorted list: the first letter, case and accents folded, when it differs
	/// from the previous name's, else "".
	static func sectionLetters(names: [String]) -> [String] {
		var letters: [String] = []
		letters.reserveCapacity(names.count)
		var previous: Character??
		for name in names {
			let first = name.lowercased().folding(options: .diacriticInsensitive, locale: .current).first
			if previous == nil || previous! != first {
				letters.append(name.uppercased().folding(options: .diacriticInsensitive, locale: .current).first.map(String.init) ?? "")
			} else {
				letters.append("")
			}
			previous = .some(first)
		}
		return letters
	}
	
	// Name and SIP address of each listed contact -> its model (the first one, as a scan of the list finds), so that
	// history and conversation rows do not scan the whole list each. Written on the main thread, read anywhere.
	private let avatarIndexLock = NSLock()
	private var avatarIndex: [String: ContactAvatarModel] = [:]
	
	private static func avatarKey(name: String, address: String) -> String {
		return name + "\u{1}" + address
	}
	
	private func rebuildAvatarIndex() {
		var index: [String: ContactAvatarModel] = [:]
		index.reserveCapacity(avatarListModel.count)
		for model in avatarListModel where model.friend != nil {
			let key = ContactsManager.avatarKey(name: model.name, address: model.address)
			if index[key] == nil {
				index[key] = model
			}
		}
		avatarIndexLock.lock()
		avatarIndex = index
		avatarIndexLock.unlock()
	}
	
	/// The model in the contacts list of this friend (same name and SIP address), or nil. Core queue (reads the friend).
	func avatarModel(for friend: Friend) -> ContactAvatarModel? {
		let key = ContactsManager.avatarKey(name: friend.name ?? "", address: friend.address?.asStringUriOnly() ?? "")
		avatarIndexLock.lock()
		defer { avatarIndexLock.unlock() }
		return avatarIndex[key]
	}
	
	@Published var starredChangeTrigger = UUID()
	private var cancellables = Set<AnyCancellable>()
	
	private var coreDelegate: CoreDelegate?
	private var friendListDelegate: FriendListDelegate?
	private var magicSearchDelegate: MagicSearchDelegate?
	
	private init() {}

	// Display name of a contact: first and last name when available,
	// falling back to the organization name when neither is set.
	static func contactDisplayName(firstName: String, lastName: String, organization: String) -> String {
		let fullName = [firstName, lastName]
			.map { $0.trimmingCharacters(in: .whitespaces) }
			.filter { !$0.isEmpty }
			.joined(separator: " ")

		if !fullName.isEmpty {
			return fullName
		}

		return organization.trimmingCharacters(in: .whitespaces)
	}
	
	func fetchContacts() {
		self.coreContext.doOnCoreQueue { core in
			self.nativeImportGeneration += 1
			let generation = self.nativeImportGeneration
			self.nativeImportLock.lock()
			self.nativeImportLatest = generation
			self.nativeImportLock.unlock()
			
			if core.globalState == GlobalState.Shutdown || core.globalState == GlobalState.Off {
				print("\(#function) - Core is being stopped or already destroyed, abort")
			} else {
				do {
					self.friendList = try core.getFriendListByName(name: self.nativeAddressBookFriendList) ?? core.createFriendList()
				} catch let error {
					print("\(#function) - Failed to enumerate contacts: \(error)")
				}
				
				if let friendList = self.friendList {
					if friendList.displayName == nil || friendList.displayName!.isEmpty {
						print("\(#function) - Friend list '\(self.nativeAddressBookFriendList)' didn't exist yet, let's create it")
						friendList.databaseStorageEnabled = false // We don't want to store local address-book in DB
						friendList.displayName = self.nativeAddressBookFriendList
						core.addFriendList(list: friendList)
					} else {
						print("\(#function) - Friend list '\(friendList.displayName!) found, removing existing friends if any")
						friendList.friends.forEach { friend in
							_ = friendList.removeFriend(linphoneFriend: friend)
						}
					}
				}
				
				do {
					self.linphoneFriendList = try core.getFriendListByName(name: self.linphoneAddressBookFriendList) ?? core.createFriendList()
				} catch let error {
					print("\(#function) - Failed to enumerate contacts: \(error)")
				}
				
				if let linphoneFriendList = self.linphoneFriendList {
					if linphoneFriendList.displayName == nil || linphoneFriendList.displayName!.isEmpty {
						print("\(#function) - Friend list \(self.linphoneAddressBookFriendList) didn't exist yet, let's create it")
						linphoneFriendList.databaseStorageEnabled = true
						linphoneFriendList.displayName = self.linphoneAddressBookFriendList
						core.addFriendList(list: linphoneFriendList)
					}
				}
                
                do {
                    self.tempRemoteFriendList = try core.getFriendListByName(name: self.tempRemoteAddressBookFriendList) ?? core.createFriendList()
                } catch let error {
                    print("\(#function) - Failed to enumerate contacts: \(error)")
                }
                
                if let tempRemoteFriendList = self.tempRemoteFriendList {
                    if tempRemoteFriendList.displayName == nil || tempRemoteFriendList.displayName!.isEmpty {
                        print("\(#function) - Friend list \(self.tempRemoteAddressBookFriendList) didn't exist yet, let's create it")
                        tempRemoteFriendList.databaseStorageEnabled = true
                        tempRemoteFriendList.displayName = self.tempRemoteAddressBookFriendList
                        core.addFriendList(list: tempRemoteFriendList)
                    }
                }
				
				self.invalidateFriendIndex()
				self.refreshCardDavContacts()
			}
			
			if !AppServices.corePreferences.importNativeContacts {
				// The native friend list was emptied above, so previously imported contacts go too
				Log.info("[ContactsManager] Native address book import is disabled, not reading device contacts")
				self.addFriendListDelegate()
				self.addCoreDelegate(core: core)
				MagicSearchSingleton.shared.searchForContacts()
				return
			}
			
			// read here, on the core queue: the import queue does not touch the core's configuration
			let photosAsBase64 = self.linphoneAddressBookFriendList != AppServices.corePreferences.friendListInWhichStoreNewlyCreatedFriends
			let store = CNContactStore()
			store.requestAccess(for: .contacts) { (granted, error) in
				if let error = error {
					print("\(#function) - failed to request access", error)
					self.addFriendListDelegate()
					self.addCoreDelegate(core: core)
					MagicSearchSingleton.shared.searchForContacts()
					return
				}
				if granted {
					self.nativeImportQueue.async {
						self.importNativeContacts(store: store, generation: generation, photosAsBase64: photosAsBase64)
					}
				} else {
					print("\(#function) - access denied")
					self.addFriendListDelegate()
					self.addCoreDelegate(core: core)
					MagicSearchSingleton.shared.searchForContacts()
				}
			}
		}
	}
	
	private func isNativeImportCurrent(_ generation: Int) -> Bool {
		nativeImportLock.lock()
		defer { nativeImportLock.unlock() }
		return nativeImportLatest == generation
	}
	
	/// Reads the device address book into the native friend list. Import queue: the contacts and their pictures are
	/// read and saved here, and only the friends are written on the core queue, `nativeImportChunk` at a time, so
	/// that other core queue tasks run in between.
	private func importNativeContacts(store: CNContactStore, generation: Int, photosAsBase64: Bool) {
		let keys = [CNContactEmailAddressesKey, CNContactPhoneNumbersKey,
					CNContactFamilyNameKey, CNContactGivenNameKey, CNContactNicknameKey,
					CNContactPostalAddressesKey, CNContactIdentifierKey,
					CNInstantMessageAddressUsernameKey, CNContactInstantMessageAddressesKey,
					CNContactOrganizationNameKey, CNContactImageDataAvailableKey, CNContactImageDataKey, CNContactThumbnailImageDataKey]
		let request = CNContactFetchRequest(keysToFetch: keys as [CNKeyDescriptor])
		
		var pending: [(contact: Contact, photo: String)] = []
		// an initials picture is encoded once per initials, not once per contact (most of the import's time)
		var encodedInitials: [String: Data] = [:]
		let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
		func addPending() {
			guard !pending.isEmpty else { return }
			let chunk = pending
			pending = []
			self.coreContext.doOnCoreQueue { core in
				guard generation == self.nativeImportGeneration, let friendList = self.friendList else { return }
				for entry in chunk {
					do {
						let friend = try self.writeFriend(core: core, result: entry.photo, contact: entry.contact, existingFriend: nil)
						_ = friendList.addLocalFriend(linphoneFriend: friend)
					} catch {
						print("saveFriend - Failed to save friend:", error)
					}
				}
				self.invalidateFriendIndex()
			}
		}
		
		do {
			try store.enumerateContacts(with: request, usingBlock: { (contact, stop) in
				if !self.isNativeImportCurrent(generation) {
					stop.pointee = true
					return
				}
				
				let newContact = Contact(
					identifier: contact.identifier,
					firstName: contact.givenName,
					lastName: contact.familyName,
					organizationName: contact.organizationName,
					jobTitle: "",
					displayName: contact.nickname,
					sipAddresses: contact.instantMessageAddresses.map { $0.value.service.lowercased() == "SIP".lowercased() ? $0.value.username : "" },
					phoneNumbers: contact.phoneNumbers.map { PhoneNumber(numLabel: $0.label ?? "", num: $0.value.stringValue)},
					imageData: ""
				)
				
				let prefix: String
				let encoded: Data?
				if let thumbnail = UIImage(data: contact.thumbnailImageData ?? Data()) {
					prefix = ""
					encoded = thumbnail.jpegData(compressionQuality: 1) ?? thumbnail.pngData()
				} else {
					prefix = "-default"
					let initials = ContactsManager.initials(firstName: contact.givenName, lastName: contact.familyName, organization: contact.organizationName)
					if let known = encodedInitials[initials] {
						encoded = known
					} else {
						let image = self.textToImage(firstName: contact.givenName, lastName: contact.familyName, organization: contact.organizationName)
						encoded = image.jpegData(compressionQuality: 1) ?? image.pngData()
						encodedInitials[initials] = encoded
					}
				}
				// as saveImage: a picture that cannot be encoded leaves the contact out
				guard let data = encoded else { return }
				var photo = ""
				let name = contact.givenName + contact.familyName
				let fileName = (name + prefix + ".png").replacingOccurrences(of: " ", with: "")
				if !prefix.isEmpty, !photosAsBase64, let documents = documents,
				   let onDisk = try? Data(contentsOf: documents.appendingPathComponent(fileName)), onDisk == data {
					// the same initials picture as the last start: not written again
					photo = fileName
				} else {
					self.awaitDataWrite(data: data, name: name, prefix: prefix, base64: photosAsBase64) { photo = $0 }
				}
				
				pending.append((contact: newContact, photo: photo))
				if pending.count >= ContactsManager.nativeImportChunk {
					addPending()
				}
			})
		} catch let error {
			print("\(#function) - Failed to enumerate contact", error)
		}
		addPending()
		
		self.coreContext.doOnCoreQueue { core in
			// a newer fetch finishes its own import
			guard generation == self.nativeImportGeneration else { return }
			DispatchQueue.main.async {
				self.addFriendListDelegate()
				self.addCoreDelegate(core: core)
				MagicSearchSingleton.shared.searchForContacts()
				// rows made while the import ran (the conversations list of a cold start, a text that came in) have
				// no contact names yet: the core queue no longer waits for the import
				NotificationCenter.default.post(name: NSNotification.Name("NativeContactsImported"), object: nil)
			}
		}
	}
	
	func textToImage(firstName: String?, lastName: String?, organization: String? = nil) -> UIImage {
		let textToDisplay = ContactsManager.initials(firstName: firstName, lastName: lastName, organization: organization)

		if textToDisplay.isEmpty, let silhouette = UIImage(named: "profil-picture-default") {
			return silhouette
		}

		// The picture depends only on the initials, and list rows ask for it in their body on every redraw:
		// drawing it each time (about 1 ms) froze the start call screen for 1.8 s with 1,000 contacts
		if let cached = ContactsManager.initialsImages.object(forKey: textToDisplay as NSString) {
			return cached
		}
		let image = drawInitials(textToDisplay)
		ContactsManager.initialsImages.setObject(image, forKey: textToDisplay as NSString)
		return image
	}

	/// The initials textToImage draws ("" for the default silhouette)
	static func initials(firstName: String?, lastName: String?, organization: String? = nil) -> String {
		// Initials come from letters only: a bare phone number like "(206) 818-0879" or "+12068180879"
		// has none ("(8" and "+" are not initials) and gets the default silhouette instead.
		func letterWords(_ text: String?) -> [String] {
			return (text ?? "")
				.split(whereSeparator: { $0.isWhitespace })
				.map { String($0.filter { $0.isLetter }) }
				.filter { !$0.isEmpty }
		}
		let firstParts = letterWords(firstName)
		let lastParts = letterWords(lastName)

		let firstInitial = firstParts.first?.first.map(String.init) ?? ""
		let secondInitial = firstParts.count > 1 ? firstParts[1].first.map(String.init) ?? "" : ""

		let lastInitial = lastParts.first?.first.map(String.init) ?? ""
		let organizationInitial = letterWords(organization).first?.first.map(String.init) ?? ""

		let textToDisplay: String

		if !firstInitial.isEmpty && !secondInitial.isEmpty {
			textToDisplay = firstInitial.uppercased() + secondInitial.uppercased()
		} else if !firstInitial.isEmpty {
			textToDisplay = firstInitial.uppercased() + lastInitial.uppercased()
		} else if !lastInitial.isEmpty {
			textToDisplay = lastInitial.uppercased()
		} else {
			textToDisplay = organizationInitial.uppercased()
		}
		return textToDisplay
	}

	/// Initials pictures by initials (NSCache is safe from any thread)
	private static let initialsImages = NSCache<NSString, UIImage>()

	private func drawInitials(_ textToDisplay: String) -> UIImage {
		let size = CGSize(width: 200, height: 200)
		let renderer = UIGraphicsImageRenderer(size: size)

		return renderer.image { _ in
			let rect = CGRect(origin: .zero, size: size)
			
			UIColor(Color.grayMain2c200).setFill()
			UIBezierPath(roundedRect: rect, cornerRadius: 10).fill()
			
			let paragraph = NSMutableParagraphStyle()
			paragraph.alignment = .center

			let attributes: [NSAttributedString.Key: Any] = [
				.font: UIFont(name: "NotoSans-ExtraBold", size: 80) ?? UIFont.boldSystemFont(ofSize: 80),
				.foregroundColor: UIColor(Color.grayMain2c600),
				.paragraphStyle: paragraph
			]

			let textSize = textToDisplay.size(withAttributes: attributes)
			let textRect = CGRect(
				x: (size.width - textSize.width) / 2,
				y: (size.height - textSize.height) / 2,
				width: textSize.width,
				height: textSize.height
			)

			textToDisplay.draw(in: textRect, withAttributes: attributes)
		}
	}
	
	func imageFromBase64(_ base64String: String) -> UIImage? {
		let cleanedString: String
		if let range = base64String.range(of: "base64,") {
			cleanedString = String(base64String[range.upperBound...])
		} else {
			cleanedString = base64String
		}
		
		guard let imageData = Data(base64Encoded: cleanedString, options: .ignoreUnknownCharacters) else {
			print("Error: failed to decode Base64 string")
			return nil
		}
		
		return UIImage(data: imageData)
	}
	
	func saveImage(image: UIImage, name: String, prefix: String, contact: Contact, linphoneFriend: String, existingFriend: Friend?, editingFriend: Bool = false, completion: @escaping () -> Void) {
		guard let data = image.jpegData(compressionQuality: 1) ?? image.pngData() else {
			return
		}
		
		let base64Tmp = existingFriend?.friendList?.type == .CardDAV || linphoneAddressBookFriendList != AppServices.corePreferences.friendListInWhichStoreNewlyCreatedFriends
		
		awaitDataWrite(data: data, name: name, prefix: prefix, base64: base64Tmp) { result in
			if existingFriend?.friendList?.type != .CardDAV
				|| (existingFriend?.friendList?.type == .CardDAV && linphoneFriend == self.linphoneAddressBookFriendList)
				|| (editingFriend && linphoneFriend == AppServices.corePreferences.friendListInWhichStoreNewlyCreatedFriends) {
				self.saveFriend(result: result, contact: contact, existingFriend: existingFriend) { resultFriend in
					self.coreContext.doOnCoreQueue { core in
						if let friend = resultFriend {
							if linphoneFriend != self.nativeAddressBookFriendList && existingFriend == nil {
								if let linphoneFL = self.linphoneFriendList, linphoneFriend == linphoneFL.displayName {
									_ = linphoneFL.addFriend(linphoneFriend: friend)
								} else if let linphoneFL = core.friendsLists.first(where: { $0.type == .CardDAV && $0.displayName == AppServices.corePreferences.friendListInWhichStoreNewlyCreatedFriends }) {
									if linphoneFL.type == .CardDAV {
										_ = linphoneFL.addFriend(linphoneFriend: friend)
									}
								} else if let linphoneFL = self.tempRemoteFriendList {
									if friend.friendList?.type != .CardDAV {
										_ = linphoneFL.addFriend(linphoneFriend: friend)
									}
								}
							} else if existingFriend == nil {
								if let friendListTmp = self.friendList {
									_ = friendListTmp.addLocalFriend(linphoneFriend: friend)
								}
							}
						}
						self.invalidateFriendIndex()
						
						DispatchQueue.main.async {
							completion()
						}
					}
				}
			} else {
				DispatchQueue.main.async {
					completion()
				}
			}
		}
	}

	
	func saveFriend(result: String, contact: Contact, existingFriend: Friend?, completion: @escaping (Friend?) -> Void) {
		self.coreContext.doOnCoreQueue { core in
			do {
				let friend = try self.writeFriend(core: core, result: result, contact: contact, existingFriend: existingFriend)
				completion(friend)
			} catch {
				print("saveFriend - Failed to save friend:", error)
				completion(nil)
			}
		}
	}

	/// saveFriend's work, done in place. Core queue.
	private func writeFriend(core: Core, result: String, contact: Contact, existingFriend: Friend?) throws -> Friend {
		// Create or use existing friend
		let friend = try existingFriend ?? core.createFriend()
		
		// Strong capture in closure to avoid threading issues
		friend.edit()
		
		friend.nativeUri = contact.identifier
		let displayName = ContactsManager.contactDisplayName(
			firstName: contact.firstName,
			lastName: contact.lastName,
			organization: contact.organizationName
		)
		try friend.setName(newValue: displayName.isEmpty ? " " : displayName)
		
		// Safely update vCard
		if let vcard = friend.vcard {
			vcard.givenName = contact.firstName
			vcard.familyName = contact.lastName
		}
		
		friend.organization = contact.organizationName
		friend.jobTitle = contact.jobTitle
		
		// Clear existing addresses and add new ones
		friend.addresses.forEach { friend.removeAddress(address: $0) }
		for sipAddress in contact.sipAddresses where !sipAddress.isEmpty {
			if let address = LinphoneUtils.interpretUrl(core: core, url: sipAddress),
			   !friend.addresses.contains(where: { $0.asString() == address.asString() }) {
				friend.addAddress(address: address)
			}
		}
		
		// Clear existing phone numbers and add new ones
		friend.phoneNumbersWithLabel.forEach { friend.removePhoneNumberWithLabel(phoneNumber: $0) }
		for phone in contact.phoneNumbers {
			do {
				// system labels come wrapped as "_$!<Mobile>!$_"; a custom label like "Front Desk" is used as is
				let labelDrop = phone.numLabel.hasPrefix("_$!<") && phone.numLabel.hasSuffix(">!$_")
					? String(phone.numLabel.dropFirst(4).dropLast(4)) : phone.numLabel
				let phoneNumber = try Factory.Instance.createFriendPhoneNumber(phoneNumber: phone.num, label: labelDrop)
				friend.addPhoneNumberWithLabel(phoneNumber: phoneNumber)
			} catch {
				print("saveFriend - Failed to create friend phone number for \(phone.numLabel):", error)
			}
		}
		
		// Set photo
		friend.photo = (friend.friendList?.type != .CardDAV && self.linphoneAddressBookFriendList == AppServices.corePreferences.friendListInWhichStoreNewlyCreatedFriends ? "file:/" : "") + result
		
		// Linphone subscription settings
		try friend.setSubscribesenabled(newValue: false)
		try friend.setIncsubscribepolicy(newValue: .SPDeny)
		
		// Commit changes
		friend.done()
		invalidateFriendIndex()

		return friend
	}

	
	func getImagePath(friendPhotoPath: String) -> URL {
		let friendPath = String(friendPhotoPath.dropFirst(6))
		
		let imagePath = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!.appendingPathComponent(friendPath)
		
		return imagePath
	}
	
	func awaitDataWrite(data: Data, name: String, prefix: String, base64: Bool? = false, completion: @escaping (String) -> Void) {
		guard let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
			completion("")
			return
		}
		if base64 == false {
			do {
				let fileName = name + prefix + ".png"
				
				let fileURL = directory.appendingPathComponent(fileName.replacingOccurrences(of: " ", with: ""))
				
				try data.write(to: fileURL)
				completion(fileName.replacingOccurrences(of: " ", with: ""))
			} catch {
				print("Error writing image: \(error)")
				completion("")
			}
		} else {
			do {
				let fileName = name + prefix + ".png"
				
				let fileURL = directory.appendingPathComponent(fileName.replacingOccurrences(of: " ", with: ""))
				
				try data.write(to: fileURL)
				
				if prefix.isEmpty {
					let base64 = data.base64EncodedString()
					completion("data:image/jpeg;base64,\(base64)")
				} else {
					completion("")
				}
			} catch {
				print("Error writing image: \(error)")
				completion("")
			}
		}
	}
	
	func getFriendWithContact(contact: Contact) -> Friend? {
		if friendList != nil {
			let friend = friendList!.friends.first(where: {$0.nativeUri == contact.identifier})
			if friend == nil && friendList != nil {
				return linphoneFriendList!.friends.first(where: {$0.nativeUri == contact.identifier})
			}
			return friend
		} else {
			return nil
		}
	}
	
	/// The contact of an address: the first friend, over the native, Linphone, temporary remote and CardDAV lists in
	/// that order, that holds the address (same URI, or same username on the same domain, the username also in its
	/// +1 / 1 / 10 digit spellings) or one of its phone numbers (the same rules: digits, NANP spellings, or the
	/// account's normalized form). Calls arrive as +14253338358, texts as 14253338358 and contacts hold whatever was
	/// typed (android #36).
	/// Every list row asks this; walking all friends each time (with an SDK call per phone number) cost about 2 ms
	/// per row with a 1,000 entry directory, so it reads a table of all friends' keys, built on first use and
	/// dropped whenever contacts, friend lists or the default account change.
	func getFriendWithAddress(address: Address?) -> Friend? {
		guard let address = address, let clonedAddress = address.clone() else {
			return nil
		}
		
		clonedAddress.clean()
		let sipUri = clonedAddress.asStringUriOnly()
		
		let core = CoreContext.shared.mCore
		let account = core?.defaultAccount
		let index = friendIndex(core: core, account: account)

		let incomingUsername = address.username ?? ""
		let incomingDomain = address.domain?.lowercased() ?? ""
		var keys = ["uri:" + sipUri]
		if !incomingUsername.isEmpty {
			keys.append("user:" + incomingUsername + "@" + incomingDomain)
			for variant in LinphoneUtils.nanpPhoneNumberVariants(incomingUsername) {
				keys.append("user:" + variant + "@" + incomingDomain)
			}
		}
		if let digits = LinphoneUtils.phoneNumberFromSipEntry(incomingUsername) {
			keys.append("tel:" + digits)
		}
		if let normalized = account?.normalizePhoneNumber(username: incomingUsername), !normalized.isEmpty {
			keys.append("norm:" + normalized)
		}

		var best: (rank: Int, friend: Friend)?
		for key in keys {
			if let hit = index.byKey[key], best == nil || hit.rank < best!.rank {
				best = hit
			}
		}
		return best?.friend
	}

	private struct FriendIndex {
		let account: OpaquePointer?
		/// key -> first friend holding it, with its place in the search order
		let byKey: [String: (rank: Int, friend: Friend)]
	}

	private var friendIndexCache: FriendIndex?
	private let friendIndexLock = NSLock()

	/// Drops the lookup table; the next lookup builds it again. Any queue.
	func invalidateFriendIndex() {
		friendIndexLock.lock()
		friendIndexCache = nil
		friendIndexLock.unlock()
	}

	private func friendIndex(core: Core?, account: Account?) -> FriendIndex {
		friendIndexLock.lock()
		defer { friendIndexLock.unlock() }
		if let cached = friendIndexCache, cached.account == account?.getCobject {
			return cached
		}
		let started = CFAbsoluteTimeGetCurrent()
		var lists: [FriendList] = [self.friendList, self.linphoneFriendList, self.tempRemoteFriendList].compactMap { $0 }
		if let core {
			// after the address book and CardDAV, so a contact of one's own keeps its name over a directory entry
			lists += core.friendsLists.filter { $0.type == .CardDAV }
			lists += core.friendsLists.filter { $0.type == .VCard4 }
		}
		var byKey: [String: (rank: Int, friend: Friend)] = [:]
		var rank = 0
		func add(_ key: String, _ friend: Friend) {
			if byKey[key] == nil { byKey[key] = (rank, friend) }
		}
		for list in lists {
			for friend in list.friends {
				for friendAddress in friend.addresses {
					add("uri:" + friendAddress.asStringUriOnly(), friend)
					// a username matches the incoming one or one of its NANP spellings (that relation goes both ways)
					if let username = friendAddress.username, !username.isEmpty {
						add("user:" + username + "@" + (friendAddress.domain?.lowercased() ?? ""), friend)
					}
				}
				for phone in friend.phoneNumbers {
					if let digits = LinphoneUtils.phoneNumberFromSipEntry(phone) {
						add("tel:" + digits, friend)
						for variant in LinphoneUtils.nanpPhoneNumberVariants(digits) {
							add("tel:" + variant, friend)
						}
					}
					if let normalized = account?.normalizePhoneNumber(username: phone), !normalized.isEmpty {
						add("norm:" + normalized, friend)
					}
				}
				rank += 1
			}
		}
		let index = FriendIndex(account: account?.getCobject, byKey: byKey)
		friendIndexCache = index
		Log.info("\(ContactsManager.TAG) Contact lookup table built: \(rank) contacts, \(byKey.count) keys, \(Int((CFAbsoluteTimeGetCurrent() - started) * 1000)) ms")
		return index
	}
	
	func getFriendWithAddressInCoreQueue(address: Address?, completion: @escaping (Friend?) -> Void) {
		self.coreContext.doOnCoreQueue { _ in
			completion(self.getFriendWithAddress(address: address))
		}
	}
	
	func addFriendListDelegate() {
		self.coreContext.doOnCoreQueue { core in
			// Not the SDK's switch (core.friendListSubscriptionEnabled): it writes [net] friendlist_subscription_enabled=1
			// to the config the notification extension shares, so the extension's own core came up with every list on,
			// and it made the SDK end and restart every subscription at each background and foreground on its own.
			// The app's switch turns the lists on (the directory a few at a time).
			self.applyPresenceSubscriptions(core: core, reason: "contacts loaded")
			core.friendsLists.forEach { friendList in
				if friendList.subscriptionsEnabled && friendList.getCobject != self.directoryWatchedList?.getCobject {
					friendList.updateSubscriptions()
				}
			}
			
			if let friendListDelegateToDelete = self.friendListDelegate {
				core.friendsLists.forEach { friendList in
					friendList.removeDelegate(delegate: friendListDelegateToDelete)
				}
			}
			self.friendListDelegate = nil
			
			let friendListDelegateTmp = FriendListDelegateStub(
				onContactCreated: { (friendList: FriendList, linphoneFriend: Friend) in
					Log.info("\(ContactsManager.TAG) FriendListDelegateStub onContactCreated")
					self.invalidateFriendIndex()
				},
				onContactDeleted: { (friendList: FriendList, linphoneFriend: Friend) in
					Log.info("\(ContactsManager.TAG) FriendListDelegateStub onContactDeleted")
					self.invalidateFriendIndex()
				},
				onContactUpdated: { (friendList: FriendList, newFriend: Friend, oldFriend: Friend) in
					Log.info("\(ContactsManager.TAG) FriendListDelegateStub onContactUpdated")
					self.invalidateFriendIndex()
				},
				onSyncStatusChanged: { (friendList: FriendList, status: FriendList.SyncStatus?, message: String?) in
					self.invalidateFriendIndex()
					Log.info("\(ContactsManager.TAG) FriendListDelegateStub onSyncStatusChanged \(friendList.displayName ?? "No Display Name") -- Status: \(status != nil ? String(describing: status!) : "No Status")")
					if status == .Successful {
						if friendList.type == .VCard4 {
							self.enableDirectoryPresenceSubscriptions(friendList: friendList, core: core)
							self.copyDirectoryEntries(friendList: friendList, core: core)
							return
						}
                        if friendList.displayName != self.nativeAddressBookFriendList && friendList.displayName != self.linphoneAddressBookFriendList {
                            if let tempRemoteFriendList = self.tempRemoteFriendList {
								tempRemoteFriendList.friends.forEach { friend in
									if let friendAddress = friend.address,
									   friendList.friends.contains(where: { $0.address?.weakEqual(address2: friendAddress) == true }) {
										_ = tempRemoteFriendList.removeFriend(linphoneFriend: friend)
									}
                                }
                            }
                        }
                        
                        let dispatchGroup = DispatchGroup()
						friendList.friends.forEach { friend in
                            dispatchGroup.enter()
							let addressTmp = friend.address?.clone()?.asStringUriOnly() ?? ""
							
							let newContact = Contact(
								identifier: UUID().uuidString,
								firstName: friend.firstName ?? addressTmp,
								lastName: friend.lastName ?? "",
								organizationName: friend.organization ?? "",
								jobTitle: friend.jobTitle ?? "",
								displayName: friend.address?.displayName ?? "",
								sipAddresses: friend.addresses.map { $0.asStringUriOnly() },
								phoneNumbers: friend.phoneNumbersWithLabel.map { PhoneNumber(numLabel: $0.label ?? "", num: $0.phoneNumber)},
								imageData: ""
							)
							
							let image: UIImage?
							
							if let photo = friend.photo, !photo.isEmpty, friendList.type == .CardDAV {
								if let imageTmp = self.imageFromBase64(photo) {
									image = imageTmp
									if let image = image {
										self.saveImage(
											image: image,
											name: friend.name ?? addressTmp,
											prefix: "",
											contact: newContact, linphoneFriend: friendList.displayName ?? "No Display Name", existingFriend: friend.friendList?.type == .CardDAV ? friend : nil) {
												dispatchGroup.leave()
											}
									}
								} else {
									image = self.textToImage(firstName: friend.name ?? addressTmp, lastName: "")
									if let image = image {
										self.saveImage(
											image: image,
											name: friend.name ?? addressTmp,
											prefix: "-default",
											contact: newContact, linphoneFriend: friendList.displayName ?? "No Display Name", existingFriend: friend.friendList?.type == .CardDAV ? friend : nil) {
												dispatchGroup.leave()
											}
									}
								}
							} else {
								image = self.textToImage(firstName: friend.name ?? addressTmp, lastName: "")
								if let image = image {
									self.saveImage(
										image: image,
										name: friend.name ?? addressTmp,
										prefix: "-default",
										contact: newContact, linphoneFriend: friendList.displayName ?? "No Display Name", existingFriend: friend.friendList?.type == .CardDAV ? friend : nil) {
											dispatchGroup.leave()
										}
								}
							}
						}
                        
                        dispatchGroup.notify(queue: .main) {
							self.coreContext.doOnCoreQueue { _ in
								MagicSearchSingleton.shared.searchForContacts()
								if let linphoneFL = self.tempRemoteFriendList {
									linphoneFL.updateSubscriptions()
								}
							}
                        }
					}
				},
				onPresenceReceived: { (friendList: FriendList, friends: [Friend?]) in
					Log.info("\(ContactsManager.TAG) FriendListDelegateStub onPresenceReceived \(friends.count)")
					if (friendList.isSubscriptionBodyless) {
						Log.info("\(ContactsManager.TAG) Bodyless friendlist \(friendList.displayName ?? "No Display Name") presence received")
						
						if friendList.displayName != self.nativeAddressBookFriendList && friendList.displayName != self.linphoneAddressBookFriendList {
							if let tempRemoteFriendList = self.tempRemoteFriendList {
								tempRemoteFriendList.friends.forEach { friend in
									if let friendAddress = friend.address,
									   friends.contains(where: { $0?.address?.weakEqual(address2: friendAddress) == true }) {
										_ = tempRemoteFriendList.removeFriend(linphoneFriend: friend)
									}
								}
							}
						}
						
						let dispatchGroup = DispatchGroup()
						
						friends.forEach { friend in
							dispatchGroup.enter()
							if let friend = friend {
								let addressTmp = friend.address?.clone()?.asStringUriOnly() ?? ""
								Log.debug("\(ContactsManager.TAG) Newly discovered SIP Address \(addressTmp) for friend \(friend.name ?? "No Name") in bodyless list \(friendList.displayName ?? "No Display Name")")
								
								let newContact = Contact(
									identifier: UUID().uuidString,
									firstName: friend.name ?? addressTmp,
									lastName: "",
									organizationName: "",
									jobTitle: "",
									displayName: friend.address?.displayName ?? "",
									sipAddresses: friend.addresses.map { $0.asStringUriOnly() },
									phoneNumbers: [],
									imageData: ""
								)
								
								let image = self.textToImage(firstName: friend.name ?? addressTmp, lastName: "")
								self.saveImage(
									image: image,
									name: friend.name ?? addressTmp,
									prefix: "-default",
									contact: newContact, linphoneFriend: friendList.displayName ?? "No Display Name", existingFriend: nil) {
										dispatchGroup.leave()
									}
							}
						}
						
						dispatchGroup.notify(queue: .main) {
							self.coreContext.doOnCoreQueue { _ in
								MagicSearchSingleton.shared.searchForContacts()
								if let linphoneFL = self.tempRemoteFriendList {
									linphoneFL.updateSubscriptions()
								}
							}
						}
					}
				},
				onNewSipAddressDiscovered: { (friendList: FriendList, linphoneFriend: Friend, sipUri: String) in
					Log.info("\(ContactsManager.TAG) FriendListDelegateStub onNewSipAddressDiscovered \(linphoneFriend.name ?? "")")
					self.invalidateFriendIndex()
					var addedAvatarListModel: [ContactAvatarModel] = []
					if !self.avatarListModel.contains(where: {$0.friend?.name == linphoneFriend.name}) {
						if let address = try? Factory.Instance.createAddress(addr: sipUri) {
							linphoneFriend.edit()
							linphoneFriend.addAddress(address: address)
							linphoneFriend.done()
							
							let addressTmp = linphoneFriend.address?.clone()?.asStringUriOnly() ?? ""
							addedAvatarListModel.append(
								ContactAvatarModel(
									friend: linphoneFriend,
									name: linphoneFriend.name ?? "",
									address: addressTmp,
									withPresence: true
								)
							)
							
							addedAvatarListModel += self.avatarListModel
							addedAvatarListModel = addedAvatarListModel.sorted { $0.name < $1.name }
							
							DispatchQueue.main.async {
								self.avatarListModel = addedAvatarListModel
								
								NotificationCenter.default.post(
									name: NSNotification.Name("ContactAdded"),
									object: nil,
									userInfo: ["address": addressTmp]
								)
							}
						}
					}
				}
			)
			
			self.friendListDelegate = friendListDelegateTmp
			
			core.friendsLists.forEach { friendList in
				friendList.addDelegate(delegate: friendListDelegateTmp)
			}

			// VCard4 directory list can sync before this delegate attaches (its
			// onSyncStatusChanged is then missed), so enable presence here too
			core.friendsLists.forEach { friendList in
				if friendList.type == .VCard4 && !friendList.friends.isEmpty {
					self.enableDirectoryPresenceSubscriptions(friendList: friendList, core: core)
				}
			}
		}
	}

	func addCoreDelegate(core: Core) {
		self.coreContext.doOnCoreQueue { _ in
			if let coreDelegate = self.coreDelegate {
				core.removeDelegate(delegate: coreDelegate)
				self.coreDelegate = nil
			}
			
			self.coreDelegate = CoreDelegateStub(
				onNetworkReachable: { (_: Core, reachable: Bool) in
					if !reachable { self.onConnectionLost() }
				}, onFriendListCreated: { (_: Core, friendList: FriendList) in
					Log.info("\(ContactsManager.TAG) Friend list \(friendList.displayName) created")
					self.invalidateFriendIndex()
					if self.friendListDelegate != nil {
						friendList.addDelegate(delegate: self.friendListDelegate!)
					}
				}, onFriendListRemoved: { (_: Core, friendList: FriendList) in
					Log.info("\(ContactsManager.TAG) Friend list \(friendList.displayName) removed")
					self.invalidateFriendIndex()
					if self.friendListDelegate != nil {
						friendList.removeDelegate(delegate: self.friendListDelegate!)
					}
				}, onAccountRegistrationStateChanged: { (delegateCore: Core, account: Account, state: RegistrationState, _: String) in
					// the default account lost its registration: hold the directory presence back until it is registered
					// again (then CoreContext starts it over a few at a time)
					if state == .Failed, account.getCobject == (delegateCore.defaultAccount ?? delegateCore.accountList.first)?.getCobject {
						self.onConnectionLost()
					}
				}, onDefaultAccountChanged: { (delegateCore: Core, _: Account?) in
					Log.info("\(ContactsManager.TAG) Default account changed, update all contacts' model showTrust value")
					self.invalidateFriendIndex()
					//updateContactsModelDependingOnDefaultAccountMode()
					MagicSearchSingleton.shared.refreshLinphoneDomain(core: delegateCore)
				}
			)
			
			if self.coreDelegate != nil {
				core.addDelegate(delegate: self.coreDelegate!)
			}
		}
	}
	
	private func setupSubscriptions() {
		cancellables.removeAll()
		for contact in avatarListModel {
			contact.$starred
				.sink { [weak self] _ in
					self?.starredChangeTrigger = UUID()
				}
				.store(in: &cancellables)
		}
	}
	
	// Favourites on directory entries are kept by SIP URI in [app] directory_favourites, because every directory
	// sync clears the list and imports new Friend objects (the starred flag would be lost).
	private func directoryFavourites(core: Core) -> Set<String> {
		let raw = core.config?.getString(section: "app", key: "directory_favourites", defaultString: "") ?? ""
		return Set(raw.split(separator: ",").map { String($0) }.filter { !$0.isEmpty })
	}

	// The SDK ignores edits on friends of a read-only list (the provisioned directory is one): lift the flag
	// for the edit only, so the star shows until the next directory sync replaces the friends.
	func setStarred(friend: Friend, starred: Bool) {
		if friend.starred == starred { return }
		let list = friend.friendList
		let readOnly = list?.isReadOnly ?? false
		if readOnly { list?.isReadOnly = false }
		friend.edit()
		friend.starred = starred
		friend.done()
		if readOnly { list?.isReadOnly = true }
	}

	func onFavouriteChanged(friend: Friend, core: Core) {
		guard let list = friend.friendList, list.type == .VCard4 else { return }
		var favourites = directoryFavourites(core: core)
		for address in friend.addresses {
			let uri = address.asStringUriOnly()
			if friend.starred { favourites.insert(uri) } else { favourites.remove(uri) }
		}
		core.config?.setString(section: "app", key: "directory_favourites", value: favourites.sorted().joined(separator: ","))
		enableDirectoryPresenceSubscriptions(friendList: list, core: core)
	}

	// MARK: Directory copies

	/// Bumped by every directory copy run: an older run still in chunks stops. Core queue only.
	private var directoryCopyRun = 0
	private static let directoryCopyChunk = 50

	private struct DirectoryEntry {
		let key: String
		let contact: Contact
		/// what the initials picture is drawn from and named after
		let pictureName: String
		/// the entry's own name (vCard FN), kept as the copy's name
		let name: String
	}

	/// Marks a directory copy: its vCard UID (stored with it, unlike nativeUri) is this prefix and the id of the entry
	/// it copies
	static let directoryCopyMark = "an-dir|"
	/// Directory entries by id, filled by each copy run (core queue)
	private(set) var directoryOriginalById: [String: Friend] = [:]

	/// Stable id of a directory entry: its vCard UID, or the matching key for an entry without one
	static func directoryEntryId(_ friend: Friend) -> String {
		if let uid = friend.vcard?.uid, !uid.isEmpty {
			return "uid:" + uid
		}
		return directoryKey(friend)
	}

	/// The directory entry a copy was made from, when the last copy run saw it. Core queue.
	func directoryOriginal(of copy: Friend) -> Friend? {
		guard let id = ContactsManager.directoryCopyId(copy) else { return nil }
		return directoryOriginalById[id]
	}

	/// The id of the entry a directory copy was made from, nil for any other friend
	static func directoryCopyId(_ copy: Friend) -> String? {
		guard let mark = copy.vcard?.uid, mark.hasPrefix(directoryCopyMark) else { return nil }
		return String(mark.dropFirst(directoryCopyMark.count))
	}

	/// Matching key of a directory entry and of its copy: the SIP address as weakEqual compares it (user, host, port),
	/// or for an entry without one, its name and numbers.
	private static func directoryKey(_ friend: Friend) -> String {
		if let address = friend.address {
			return addressKey(address)
		}
		return "noaddress|\(friend.name ?? "")|" + friend.phoneNumbers.joined(separator: ",")
	}

	/// The list the copies of a directory go to, as saveImage chooses it for a friend of another list. Core queue.
	private func directoryCopyList(core: Core, directoryName: String) -> FriendList? {
		if let linphoneFL = self.linphoneFriendList, directoryName == linphoneFL.displayName {
			return linphoneFL
		}
		if let cardDav = core.friendsLists.first(where: {
			$0.type == .CardDAV && $0.displayName == AppServices.corePreferences.friendListInWhichStoreNewlyCreatedFriends
		}) {
			return cardDav
		}
		return self.tempRemoteFriendList ?? tempCopyList(core: core)
	}

	/// The temporary list of copies, from the core when fetchContacts has not run yet in this start (it runs at the first
	/// registration; a quick directory check came first and its copies were never made). Created when missing. Core queue.
	private func tempCopyList(core: Core) -> FriendList? {
		if let list = core.getFriendListByName(name: tempRemoteAddressBookFriendList) {
			tempRemoteFriendList = list
			return list
		}
		guard let list = try? core.createFriendList() else { return nil }
		list.databaseStorageEnabled = true
		list.displayName = tempRemoteAddressBookFriendList
		core.addFriendList(list: list)
		tempRemoteFriendList = list
		return list
	}

	/// Directory lists of earlier provisioning links: each new link (another extension, a new token) added a list and
	/// the old ones stayed in the database, so every entry showed once per list. Only the provisioned one
	/// (misc/contacts-vcard-list) is kept. Never logs the URLs: they carry access tokens. Core queue.
	func removeStaleDirectoryLists(core: Core) {
		let uri = core.config?.getString(section: "misc", key: "contacts-vcard-list", defaultString: "") ?? ""
		let stale = core.friendsLists.filter { $0.type == .VCard4 && ($0.uri ?? "") != uri }
		guard !stale.isEmpty else { return }
		var entries = 0
		for list in stale {
			entries += list.friends.count
			core.removeFriendList(list: list)
		}
		invalidateFriendIndex()
		Log.info("\(ContactsManager.TAG) Removed \(stale.count) directory list(s) of earlier provisioning links (\(entries) entries)")
	}

	/// [app] key: the one-time repair of contacts saved by older versions has run
	static let contactsRepairKey = "contacts_repair_r5"

	/// Once: the temporary list held every copy older versions saved (no entry id; a new set at each sync, some named by
	/// their number), 2,000 on a phone with a 100-entry directory, and newer copies never replaced them. The list is
	/// emptied; the directory copy run that follows saves one copy per entry. Core queue.
	func repairContactsOnce(core: Core) {
		guard let config = core.config,
			  !config.getBool(section: "app", key: ContactsManager.contactsRepairKey, defaultValue: false) else { return }
		config.setBool(section: "app", key: ContactsManager.contactsRepairKey, value: true)
		guard let temp = core.getFriendListByName(name: tempRemoteAddressBookFriendList) else { return }
		let count = temp.friends.count
		// one statement for the whole list (its friends go with it), then an empty one in its place
		core.removeFriendList(list: temp)
		tempRemoteFriendList = nil
		_ = tempCopyList(core: core)
		directoryOriginalById = [:]
		invalidateFriendIndex()
		Log.info("\(ContactsManager.TAG) Contacts repair: emptied the copies list (\(count) copies left by older versions)")
	}

	/// Copies each entry of a synced directory into the list lookups and search use, as the sync handler did one friend
	/// at a time (draw, write a picture and save, all on the core queue: 8.6 s of core queue for 1,000 entries).
	/// Copies already up to date are kept, missing initials pictures are written off the core queue, and the rest is saved
	/// in chunks so calls and messages are not held back.
	/// Each copy carries the id of its entry (vCard UID) in its own vCard UID, so a re-sync leaves exactly one copy per entry:
	/// copies of entries gone from the directory go, and so do copies an older version saved without the id (matched by
	/// address, name and numbers, which left a new copy behind each time a name or number changed). Core queue.
	func copyDirectoryEntries(friendList: FriendList, core: Core) {
		let started = CFAbsoluteTimeGetCurrent()
		directoryCopyRun += 1
		let run = directoryCopyRun
		let directoryName = friendList.displayName ?? "No Display Name"
		guard let target = directoryCopyList(core: core, directoryName: directoryName) else { return }
		// Only the temporary remote list holds nothing but copies: copies without an id are cleaned up there only
		let copiesOnly = target.getCobject == tempRemoteFriendList?.getCobject

		// Copies already in the target list: by entry id when marked, else by matching key
		var marked: [String: [Friend]] = [:]
		var unmarked: [String: [Friend]] = [:]
		for copy in target.friends {
			if let id = ContactsManager.directoryCopyId(copy) {
				marked[id, default: []].append(copy)
			} else {
				unmarked[ContactsManager.directoryKey(copy), default: []].append(copy)
			}
		}
		let usesFilePath = self.linphoneAddressBookFriendList == AppServices.corePreferences.friendListInWhichStoreNewlyCreatedFriends

		var toSave: [DirectoryEntry] = []
		var toRemove: [Friend] = []
		var kept = 0
		var originals: [String: Friend] = [:]
		// what the directory holds, to recognise copies an older version left behind
		var names = Set<String>()
		var numbers = Set<String>()
		var addresses = Set<String>()
		for friend in friendList.friends {
			let id = ContactsManager.directoryEntryId(friend)
			// the same entry twice in the directory: one copy
			guard originals[id] == nil else { continue }
			originals[id] = friend
			let addressTmp = friend.address?.clone()?.asStringUriOnly() ?? ""
			let contact = Contact(
				identifier: ContactsManager.directoryCopyMark + id,
				firstName: friend.firstName ?? addressTmp,
				lastName: friend.lastName ?? "",
				organizationName: friend.organization ?? "",
				jobTitle: friend.jobTitle ?? "",
				displayName: friend.address?.displayName ?? "",
				sipAddresses: friend.addresses.map { $0.asStringUriOnly() },
				phoneNumbers: friend.phoneNumbersWithLabel.map { PhoneNumber(numLabel: $0.label ?? "", num: $0.phoneNumber) },
				imageData: ""
			)
			let name = (friend.name ?? "").trimmingCharacters(in: .whitespaces)
			let pictureName = friend.name ?? addressTmp
			let photo = usesFilePath ? "file:/" + ContactsManager.initialsFileName(pictureName) : ""
			let key = ContactsManager.directoryKey(friend)
			if !name.isEmpty { names.insert(name.lowercased()) }
			friend.phoneNumbers.forEach { numbers.insert(WireNumberCanonicalizer.canonicalWire($0)) }
			friend.addresses.forEach { addresses.insert(ContactsManager.addressKey($0)) }

			let existing = marked.removeValue(forKey: id) ?? []
			let older = unmarked.removeValue(forKey: key) ?? []
			if existing.count == 1, older.isEmpty, ContactsManager.copyIsCurrent(existing[0], contact: contact, name: name, photo: photo) {
				kept += 1
				continue
			}
			toRemove += existing + older
			toSave.append(DirectoryEntry(key: key, contact: contact, pictureName: pictureName, name: name))
		}
		directoryOriginalById = originals
		// Copies of entries no longer in the directory
		let gone = marked.values.reduce(0) { $0 + $1.count }
		toRemove += marked.values.flatMap { $0 }
		// Copies an older version left behind when an entry's name, number or address changed
		var stale = 0
		if copiesOnly {
			for copy in unmarked.values.flatMap({ $0 }) {
				let name = (copy.name ?? "").trimmingCharacters(in: .whitespaces).lowercased()
				if names.contains(name)
					|| copy.phoneNumbers.contains(where: { numbers.contains(WireNumberCanonicalizer.canonicalWire($0)) })
					|| copy.addresses.contains(where: { addresses.contains(ContactsManager.addressKey($0)) }) {
					toRemove.append(copy)
					stale += 1
				}
			}
		}
		let readMs = Int((CFAbsoluteTimeGetCurrent() - started) * 1000)
		Log.info("\(ContactsManager.TAG) Directory copies: \(kept) up to date, \(toSave.count) to save, \(toRemove.count) to remove (\(gone) of entries gone, \(stale) left by an older version) (\(readMs) ms)")

		guard !toSave.isEmpty || !toRemove.isEmpty else {
			MagicSearchSingleton.shared.searchForContacts()
			target.updateSubscriptions()
			return
		}

		// The initials pictures need no core: draw and write the missing ones first, off the core queue
		let pictureNames = toSave.map { $0.pictureName }
		DispatchQueue.global(qos: .utility).async {
			let results = pictureNames.map { self.writeInitialsImage(name: $0, usesFilePath: usesFilePath) }
			coreQueue.async {
				self.saveDirectoryCopies(run: run, target: target, toSave: toSave, results: results, toRemove: toRemove, next: 0, coreMs: readMs)
			}
		}
	}

	/// What weakEqual compares: user, host and port
	private static func addressKey(_ address: Address) -> String {
		return "\(address.username ?? "")@\(address.domain?.lowercased() ?? ""):\(address.port)"
	}

	private static func copyIsCurrent(_ copy: Friend, contact: Contact, name: String, photo: String) -> Bool {
		let displayName = name.isEmpty
			? contactDisplayName(firstName: contact.firstName, lastName: contact.lastName, organization: contact.organizationName)
			: name
		guard copy.name == (displayName.isEmpty ? " " : displayName),
			  (copy.organization ?? "") == contact.organizationName,
			  (copy.jobTitle ?? "") == contact.jobTitle,
			  (copy.photo ?? "") == photo,
			  copy.addresses.map({ $0.asStringUriOnly() }) == contact.sipAddresses.filter({ !$0.isEmpty }) else {
			return false
		}
		let phones = copy.phoneNumbersWithLabel.map { ($0.label ?? "") + "\u{1}" + $0.phoneNumber }
		return phones == contact.phoneNumbers.map { $0.numLabel + "\u{1}" + $0.num }
	}

	/// Writes the initials picture of a directory entry unless the file is there already (same name, same initials,
	/// same picture) and gives what saveFriend expects as `result`. Any queue.
	private func writeInitialsImage(name: String, usesFilePath: Bool) -> String {
		let fileName = ContactsManager.initialsFileName(name)
		if let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
			let fileURL = directory.appendingPathComponent(fileName)
			if !FileManager.default.fileExists(atPath: fileURL.path) {
				let image = textToImage(firstName: name, lastName: "")
				if let data = image.jpegData(compressionQuality: 1) ?? image.pngData() {
					try? data.write(to: fileURL)
				}
			}
		}
		// as awaitDataWrite: the file name when photos are file paths, else nothing (a default picture has no base64)
		return usesFilePath ? fileName : ""
	}

	/// The file saveImage writes a default (initials) picture to
	private static func initialsFileName(_ name: String) -> String {
		return (name + "-default.png").replacingOccurrences(of: " ", with: "")
	}

	/// One chunk of copies per core-queue task. A newer directory sync, or a core stop, ends this run. Core queue.
	private func saveDirectoryCopies(run: Int, target: FriendList, toSave: [DirectoryEntry], results: [String], toRemove: [Friend], next: Int, coreMs: Int) {
		guard run == directoryCopyRun, let core = CoreContext.shared.mCore, core.globalState == .On,
			  core.friendsLists.contains(where: { $0.getCobject == target.getCobject }) || target.getCobject == tempRemoteFriendList?.getCobject else {
			Log.warn("\(ContactsManager.TAG) Directory copies: run stopped after \(next)/\(toSave.count) (newer sync or core stopped)")
			return
		}
		let started = CFAbsoluteTimeGetCurrent()
		if next == 0 {
			for friend in toRemove {
				_ = target.removeFriend(linphoneFriend: friend)
			}
		}
		let end = min(next + ContactsManager.directoryCopyChunk, toSave.count)
		for index in next..<end {
			do {
				let friend = try writeFriend(core: core, result: results[index], contact: toSave[index].contact, existingFriend: nil)
				friend.edit()
				friend.vcard?.uid = toSave[index].contact.identifier
				// the entry's own name (FN), not one made from its N and ORG fields
				if !toSave[index].name.isEmpty, friend.name != toSave[index].name {
					try? friend.setName(newValue: toSave[index].name)
				}
				friend.done()
				_ = target.addFriend(linphoneFriend: friend)
			} catch {
				Log.error("\(ContactsManager.TAG) Directory copies: failed to save an entry: \(error)")
			}
		}
		invalidateFriendIndex()
		let totalMs = coreMs + Int((CFAbsoluteTimeGetCurrent() - started) * 1000)
		if end < toSave.count {
			// behind whatever else waits for the core (doOnCoreQueue would run it inline from here)
			coreQueue.async {
				self.saveDirectoryCopies(run: run, target: target, toSave: toSave, results: results, toRemove: toRemove, next: end, coreMs: totalMs)
			}
			return
		}
		Log.info("\(ContactsManager.TAG) Directory copies: \(toSave.count) saved, \(toRemove.count) removed, \(totalMs) ms of core queue in \((toSave.count + ContactsManager.directoryCopyChunk - 1) / ContactsManager.directoryCopyChunk) chunk(s)")
		MagicSearchSingleton.shared.searchForContacts()
		target.updateSubscriptions()
	}

	// [app] key: content hash of the directory list the SDK last imported (see syncDirectoryIfChanged)
	private static let directoryHashKey = "directory_list_hash"
	// Core queue only: a newer check makes an older one's answer stale
	private var directoryCheckGeneration = 0
	// Watches the sync this check started: the contacts delegate may not be attached yet when it ends
	private var directorySyncWatcher: (list: FriendList, delegate: FriendListDelegate)?

	/// The SDK no longer downloads the directory on every Core start (CoreContext turns off
	/// misc/fetch_contacts_vcard_list_at_startup at Startup): parsing and storing 1,000 vCards held the core queue for
	/// over a second at every launch and every foreground. The list is fetched here off the core queue, and the SDK
	/// syncs it only when it changed, when the stored list is empty, or when the check cannot tell (any answer but
	/// 200 or 204), as it did before. Core queue.
	func syncDirectoryIfChanged(core: Core) {
		let cleanupStarted = Date()
		removeStaleDirectoryLists(core: core)
		repairContactsOnce(core: core)
		let cleanupMs = Int(Date().timeIntervalSince(cleanupStarted) * 1000)
		if cleanupMs >= 20 {
			Log.info("\(ContactsManager.TAG) Directory list cleanup took \(cleanupMs) ms of core queue")
		}
		guard let uri = core.config?.getString(section: "misc", key: "contacts-vcard-list", defaultString: ""), !uri.isEmpty,
			  let list = core.friendsLists.first(where: { $0.type == .VCard4 && $0.uri == uri }) else { return }
		let storedHash = core.config?.getString(section: "app", key: ContactsManager.directoryHashKey, defaultString: "") ?? ""
		let isEmpty = list.friends.isEmpty
		let from = core.defaultAccount?.params?.identityAddress?.asStringUriOnly()
		let userAgent = core.userAgent
		directoryCheckGeneration += 1
		let generation = directoryCheckGeneration
		DirectoryChangeCheck.fetch(uri: uri, from: from, userAgent: userAgent) { outcome in
			self.coreContext.doOnCoreQueue { core in
				guard generation == self.directoryCheckGeneration, core.globalState == .On,
					  core.friendsLists.contains(where: { $0.getCobject == list.getCobject }) else { return }
				let unchanged: Bool
				switch outcome {
				case .fetched(let hash): unchanged = !isEmpty && hash == storedHash
				case .noContent: unchanged = !isEmpty
				case .failed: unchanged = false
				}
				// never log the URL: it carries the device token
				if unchanged {
					Log.info("\(ContactsManager.TAG) Directory unchanged, keeping the stored list (\(list.friends.count) entries)")
					self.enableDirectoryPresenceSubscriptions(friendList: list, core: core)
					// a few ms when the copies are up to date; cleans up copies an older version left behind
					self.copyDirectoryEntries(friendList: list, core: core)
				} else {
					Log.info("\(ContactsManager.TAG) Directory changed or not checked, synchronizing it")
					var hash: String?
					if case .fetched(let fetched) = outcome { hash = fetched }
					self.watchDirectorySync(list: list, hash: hash)
					list.synchronizeFriendsFromServer()
				}
			}
		}
	}

	/// Remembers the hash once the SDK sync it started succeeds; a failed sync stores nothing, so the next start
	/// syncs again. Core queue.
	private func watchDirectorySync(list: FriendList, hash: String?) {
		if let old = directorySyncWatcher {
			old.list.removeDelegate(delegate: old.delegate)
			directorySyncWatcher = nil
		}
		guard let hash = hash else { return }
		let delegate = FriendListDelegateStub(onSyncStatusChanged: { [weak self] (friendList: FriendList, status: FriendList.SyncStatus, _: String) in
			guard let self = self, status != .Started else { return }
			if status == .Successful {
				friendList.core?.config?.setString(section: "app", key: ContactsManager.directoryHashKey, value: hash)
			}
			if let watcher = self.directorySyncWatcher, watcher.list.getCobject == friendList.getCobject {
				friendList.removeDelegate(delegate: watcher.delegate)
				self.directorySyncWatcher = nil
			}
		})
		list.addDelegate(delegate: delegate)
		directorySyncWatcher = (list, delegate)
	}

	func enableDirectoryPresenceSubscriptions(friendList: FriendList, core: Core) {
		guard let homeDomain = (core.defaultAccount ?? core.accountList.first)?.params?.domain else { return }
		let favourites = directoryFavourites(core: core)
		if !favourites.isEmpty {
			for friend in friendList.friends where !friend.starred
				&& friend.addresses.contains(where: { favourites.contains($0.asStringUriOnly()) }) {
				setStarred(friend: friend, starred: true)
			}
		}
		// Each watched extension is one SUBSCRIBE dialog per device through Flexisip to the PBX, so cap it:
		// favourites first, then alphabetical. The core is stopped in the background, which ends every
		// subscription until the next foreground.
		let maxWatched = 100
		var watchedFriends: [Friend] = []
		friendList.friends.sorted(by: {
			if $0.starred != $1.starred { return $0.starred }
			return ($0.name ?? "").lowercased() < ($1.name ?? "").lowercased()
		}).forEach { friend in
			let wanted = friend.addresses.contains(where: { $0.domain == homeDomain }) && watchedFriends.count < maxWatched
			if wanted {
				// the flag is set by the presence batcher, a few friends at a time
				watchedFriends.append(friend)
			} else if friend.subscribesEnabled {
				ContactsManager.setSubscribes(friend: friend, enabled: false)
			}
		}
		if let previous = directoryWatchedList, previous.getCobject != friendList.getCobject {
			directoryPresence.release(nil)
		}
		directoryWatchedList = friendList
		directoryWatched = watchedFriends
		if presenceEndingActive {
			Log.info("\(ContactsManager.TAG) Directory presence on [\(homeDomain)]: \(watchedFriends.count) extension(s), held while the core stops")
			return
		}
		let target = presenceTarget(list: friendList, core: core)
		let queued = presenceWanted(core: core)
			? directoryPresence.start(target, ordered: watchedFriends, restart: false)
			: directoryPresence.stop(target, ordered: watchedFriends)
		Log.info("\(ContactsManager.TAG) Directory presence on [\(homeDomain)]: \(watchedFriends.count) extension(s), \(queued) to change a few at a time")
		refreshPbxStatus(core: core)
	}

	// MARK: Presence switch and batches (core queue)

	/// [app] presence_subscriptions: the user's presence choice. The SDK's own switch ([net]
	/// friendlist_subscription_enabled) stays off: with it on, the SDK turns every list off when the app goes to the
	/// background and on again (all at once) when it comes back.
	static let presenceSubscriptionsKey = "presence_subscriptions"

	private lazy var directoryPresence = PresenceBatcher<Friend>(postDelayed: { delay, task in
		coreQueue.asyncAfter(deadline: .now() + delay) { task() }
	})
	/// The directory list and its watched friends, favourites first
	private var directoryWatchedList: FriendList?
	private var directoryWatched: [Friend] = []
	/// Set when the connection was lost: every directory flag was cleared then, so the next start already sends
	/// each SUBSCRIBE again and a "registered again" restart must not send the first batches a second time
	private var directoryHeldBack = false

	private func presenceWanted(core: Core) -> Bool {
		core.config?.getBool(section: "app", key: ContactsManager.presenceSubscriptionsKey, defaultValue: true) ?? true
	}

	private static func setSubscribes(friend: Friend, enabled: Bool) {
		friend.edit()
		try? friend.setSubscribesenabled(newValue: enabled)
		friend.done()
	}

	private func presenceTarget(list: FriendList, core: Core) -> PresenceBatcher<Friend>.Target {
		PresenceBatcher<Friend>.Target(
			getSubscriptionsEnabled: { list.subscriptionsEnabled },
			setSubscriptionsEnabled: { list.subscriptionsEnabled = $0 },
			isSubscribed: { $0.subscribesEnabled },
			setSubscribed: { friend, enabled in
				if friend.subscribesEnabled != enabled { ContactsManager.setSubscribes(friend: friend, enabled: enabled) }
			},
			update: { list.updateSubscriptions() },
			// the SDK only subscribes once the account is registered: flags set before that would all go out at once
			isReady: { (core.defaultAccount ?? core.accountList.first)?.state == .Ok }
		)
	}

	/// Before the core starts (Startup), and again after provisioning: the app takes the presence switch over from
	/// the SDK and keeps the user's choice in [app] presence_subscriptions.
	func takeOverPresenceSwitch(core: Core) {
		guard let config = core.config else { return }
		let sdkSwitch = config.getInt(section: "net", key: "friendlist_subscription_enabled", defaultValue: 1)
		let taken = config.hasEntry(section: "app", key: ContactsManager.presenceSubscriptionsKey) != 0
		if sdkSwitch == 0 && taken { return }
		config.setBool(section: "app", key: ContactsManager.presenceSubscriptionsKey, value: sdkSwitch != 0)
		config.setInt(section: "net", key: "friendlist_subscription_enabled", value: 0)
		Log.info("\(ContactsManager.TAG) Presence subscriptions [\(sdkSwitch != 0 ? "on" : "off")] are now turned on and off by the app, not the SDK")
		directoryPresence.release(nil)
		directoryWatchedList = nil
		directoryWatched = []
		directoryHeldBack = false
	}

	/// Core On: lists start with their subscriptions off (the SDK's switch is off). Other lists are turned on as the
	/// SDK did; the directory goes on a few at a time once its friends are known (enableDirectoryPresenceSubscriptions).
	func applyPresenceSubscriptions(core: Core, reason: String) {
		// a registration that settles while the core is being stopped must not subscribe again
		if presenceEndingActive { return }
		let wanted = presenceWanted(core: core)
		for list in core.friendsLists {
			if let watched = directoryWatchedList, watched.getCobject == list.getCobject {
				let target = presenceTarget(list: list, core: core)
				let queued = wanted ? directoryPresence.start(target, ordered: directoryWatched, restart: false)
					: directoryPresence.stop(target, ordered: directoryWatched)
				Log.info("\(ContactsManager.TAG) Directory presence \(wanted ? "on" : "off") (\(reason)), \(queued) a few at a time")
				continue
			}
			if wanted && list.type == .VCard4 { continue }
			if list.subscriptionsEnabled == wanted { continue }
			list.subscriptionsEnabled = wanted
			Log.info("\(ContactsManager.TAG) Friend list [\(list.displayName ?? "")] presence \(wanted ? "on" : "off") (\(reason))")
		}
	}

	/// Friends whose subscription endPresenceSubscriptions ended, for the log
	private var presenceEnding: [Friend] = []
	/// Set from endPresenceSubscriptions until presenceEndingDone: nothing subscribes meanwhile
	private(set) var presenceEndingActive = false

	/// The app is going to the background and its core will stop: ends every presence subscription now, while the core
	/// still runs, so that each SUBSCRIBE Expires: 0 leaves the phone. Stopping the core first left them all open on the
	/// PBX, which kept sending NOTIFYs to dialogs the app no longer had (481) until they expired. The PBX takes them
	/// without a challenge only while the dialog's nonce is fresh, hence the short subscribe_expires (linphonerc-factory).
	/// Every list is turned off, so the SDK sends all the unsubscribes at once: the directory's batches could not finish
	/// in the time the stop allows on a busy core queue. The friends keep their flags; the next start (or a return to
	/// the foreground) turns the directory on again in batches. Returns how many subscriptions are being ended.
	@discardableResult
	func endPresenceSubscriptions(core: Core) -> Int {
		var ending: [Friend] = []
		for list in core.friendsLists where list.subscriptionsEnabled {
			if let watched = directoryWatchedList, watched.getCobject == list.getCobject {
				ending += directoryPresence.invalidated ? [] : directoryWatched.filter { $0.subscribesEnabled }
				directoryPresence.release(nil)
			} else {
				ending += list.friends.filter { $0.subscribesEnabled }
			}
			list.subscriptionsEnabled = false
		}
		presenceEnding = ending
		presenceEndingActive = true
		if !ending.isEmpty {
			Log.info("\(ContactsManager.TAG) Ending \(ending.count) presence subscription(s) before the core stops")
		}
		return ending.count
	}

	/// The stop is over (core stopped, or back in the foreground): forgets the friends being ended, returns how many
	func presenceEndingDone() -> Int {
		let total = presenceEnding.count
		presenceEnding = []
		presenceEndingActive = false
		return total
	}

	/// The network was lost, or the default account is no longer registered: the SDK would send every subscription
	/// again at once when registered again. Holds the directory's back until then.
	func onConnectionLost() {
		guard let list = directoryWatchedList, let core = coreContext.mCore else {
			directoryPresence.invalidated = true
			return
		}
		directoryPresence.suspend(presenceTarget(list: list, core: core), ordered: directoryWatched)
		directoryHeldBack = true
	}

	/// Starts the presence subscriptions over (registered again after a lost connection, or the default account
	/// changed): the server may have lost them, and the SDK refuses NOTIFYs on dialogs it no longer knows. The
	/// directory list does it a few extensions at a time, other lists all at once as before.
	func restartPresenceSubscriptions(core: Core, reason: String) {
		if presenceEndingActive { return }
		for friendList in core.friendsLists {
			if let watched = directoryWatchedList, watched.getCobject == friendList.getCobject {
				guard presenceWanted(core: core) else { continue }
				let restart = !directoryHeldBack
				directoryHeldBack = false
				let queued = directoryPresence.start(presenceTarget(list: friendList, core: core), ordered: directoryWatched, restart: restart)
				Log.info("\(ContactsManager.TAG) \(reason), directory presence starts over, \(queued) extension(s) a few at a time")
				continue
			}
			guard friendList.subscriptionsEnabled else { continue }
			Log.info("\(ContactsManager.TAG) \(reason), refreshing friend list \(friendList.displayName ?? "") subscriptions")
			// friendList.updateSubscriptions() won't trigger a refresh unless a friend has changed
			friendList.subscriptionsEnabled = false
			friendList.subscriptionsEnabled = true
		}
	}

	// Directory status feed (<contacts-vcard-list URL>&view=status): FusionPBX DND and registered extensions.
	// FreeSWITCH presence only sees registrations on the SIP profile the subscription reached, so it calls desk
	// phones on other profiles "Unregistered"; the feed's registered list corrects that.
	private(set) var pbxDnd: Set<String> = []
	private(set) var pbxRegistered: Set<String>?

	func refreshPbxStatus(core: Core) {
		guard let directory = core.friendsLists.first(where: { $0.type == .VCard4 && !($0.uri ?? "").isEmpty }),
			  let base = directory.uri, base.hasPrefix("https://"),
			  let url = URL(string: base + (base.contains("?") ? "&" : "?") + "view=status") else { return }
		var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
		request.httpMethod = "GET"
		URLSession.shared.dataTask(with: request) { data, response, error in
			// never log the URL: it carries the device token
			guard error == nil, let http = response as? HTTPURLResponse, http.statusCode == 200, let data = data,
				  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
				Log.warn("\(ContactsManager.TAG) Directory status fetch failed")
				return
			}
			let dnd = Set((json["dnd"] as? [Any] ?? []).map { "\($0)" })
			let registered = (json["registered"] as? [Any]).map { Set($0.map { "\($0)" }) }
			CoreContext.shared.doOnCoreQueue { _ in
				self.pbxDnd = dnd
				self.pbxRegistered = registered
				Log.info("\(ContactsManager.TAG) Directory status: \(dnd.count) DND, \(registered?.count ?? -1) registered")
				let models = self.avatarListModel
				for model in models { model.refreshPbxStatus() }
			}
		}.resume()
	}

	func updateSubscriptionsLinphoneList() {
		self.coreContext.doOnCoreQueue { _ in
			if let linphoneFL = self.linphoneFriendList {
				linphoneFL.updateSubscriptions()
			}
		}
	}
	
	func refreshCardDavContacts() {
		self.coreContext.doOnCoreQueue { core in
			core.friendsLists.forEach{ friendList in
				if (friendList.type == .CardDAV) {
					Log.info("\(ContactsManager.TAG) Found CardDAV friend list \(friendList.displayName), starting update")
					friendList.synchronizeFriendsFromServer()
				}
			}
		}
	}
}

struct PhoneNumber {
	var numLabel: String
	var num: String
}

struct Contact: Identifiable {
	var id = UUID()
	var identifier: String
	var firstName: String
	var lastName: String
	var organizationName: String
	var jobTitle: String
	var displayName: String
	var sipAddresses: [String] = []
	var phoneNumbers: [PhoneNumber] = []
	var imageData: String
}

// swiftlint:enable line_length
// swiftlint:enable function_parameter_count

/// Tells whether the provisioned directory (misc/contacts-vcard-list) changed since the SDK last imported it, without
/// the core queue: the SDK parses and stores every vCard of the list on each sync, which holds the core queue for over
/// a second with a large directory, so it only syncs when this says the list changed.
enum DirectoryChangeCheck {
	enum Outcome {
		/// HTTP 200: hash of what the server sends now
		case fetched(String)
		/// HTTP 204: the server has nothing to show and the SDK keeps what it has
		case noContent
		/// Anything else (network error, auth, redirect...): let the SDK sync as before
		case failed
	}

	/// Keyed to the URL too, so a new URL (new domain or token) always syncs.
	static func hash(uri: String, body: Data) -> String {
		var digest = SHA256()
		digest.update(data: Data(uri.utf8))
		digest.update(data: Data([0]))
		digest.update(data: body)
		return digest.finalize().map { String(format: "%02x", $0) }.joined()
	}

	private final class NoRedirect: NSObject, URLSessionTaskDelegate {
		func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
						newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
			completionHandler(nil)
		}
	}

	/// Same request as the SDK's vCard 4 list download (Accept, From, User-Agent). The completion runs off the core queue.
	static func fetch(uri: String, from: String?, userAgent: String?, completion: @escaping (Outcome) -> Void) {
		guard let url = URL(string: uri) else {
			completion(.failed)
			return
		}
		var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
		request.setValue("text/vcard", forHTTPHeaderField: "Accept")
		if let from = from, !from.isEmpty { request.setValue(from, forHTTPHeaderField: "From") }
		if let userAgent = userAgent, !userAgent.isEmpty { request.setValue(userAgent, forHTTPHeaderField: "User-Agent") }
		let configuration = URLSessionConfiguration.ephemeral
		configuration.urlCache = nil
		let session = URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
		session.dataTask(with: request) { data, response, error in
			defer { session.finishTasksAndInvalidate() }
			guard error == nil, let http = response as? HTTPURLResponse else {
				completion(.failed)
				return
			}
			switch http.statusCode {
			case 200: completion(.fetched(hash(uri: uri, body: data ?? Data())))
			case 204: completion(.noContent)
			default: completion(.failed)
			}
		}.resume()
	}
}

// MARK: - Directory presence, a few extensions at a time

/// Starts and stops the directory presence (busy lamp) subscriptions a few extensions at a time.
///
/// Every watched extension is its own SUBSCRIBE dialog, and the PBX answers each one with a NOTIFY that the SDK parses
/// on the core queue. Turning the whole list on at once (core start, registered again after a lost connection, default
/// account change) sent up to 100 of them in one go. Here each step sends at most `batch` of them, in the given order
/// (favourites first), `stepSeconds` apart, and only once the account is registered.
///
/// How the SDK behaves, which this relies on: updating a list subscribes every friend whose subscribe flag is set and
/// that has no live subscription, and unsubscribes every friend that has a live one but no flag. So friends still
/// waiting for their step, or stopped, get their flag cleared (in memory only: the provisioned directory list is
/// read-only, nothing is written to the database), and get it back at their step or on `release`.
///
/// Not thread safe: core queue only, like the SDK objects it drives. Same rules as the Android app's PresenceBatcher.
final class PresenceBatcher<T: AnyObject> {
	struct Target {
		/// The list's own switch (FriendList.subscriptionsEnabled)
		var getSubscriptionsEnabled: () -> Bool
		var setSubscriptionsEnabled: (Bool) -> Void
		/// A friend's subscribe flag (Friend.subscribesEnabled)
		var isSubscribed: (T) -> Bool
		var setSubscribed: (T, Bool) -> Void
		/// Sends what the flags changed (FriendList.updateSubscriptions)
		var update: () -> Void
		/// Whether a SUBSCRIBE would go out now (the account is registered)
		var isReady: () -> Bool
	}

	private let postDelayed: (TimeInterval, @escaping () -> Void) -> Void
	private let batch: Int
	private let stepSeconds: TimeInterval
	private let notReadyRetrySeconds: TimeInterval

	private var generation = 0
	private var target: Target?
	/// friends whose flag this cleared and that have no live subscription: their flag is given back at their step
	private var held: [ObjectIdentifier: T] = [:]
	private var queue: [(item: T, replace: Bool)] = []
	private var stopping = false

	/// Set when the SDK dropped every subscription without a SUBSCRIBE (network lost): nothing is live anymore even
	/// where the flag is set. Cleared by the next `start`.
	var invalidated = false

	var isRunning: Bool { target != nil }

	init(postDelayed: @escaping (TimeInterval, @escaping () -> Void) -> Void, batch: Int = 10,
		 stepSeconds: TimeInterval = 0.25, notReadyRetrySeconds: TimeInterval = 1) {
		self.postDelayed = postDelayed
		self.batch = batch
		self.stepSeconds = stepSeconds
		self.notReadyRetrySeconds = notReadyRetrySeconds
	}

	/// Subscribes `ordered` (the wanted friends of the list) a batch at a time; the first batch right away.
	/// `restart` also replaces live subscriptions (after a reconnect the server may have lost them), one batch at a
	/// time as well; otherwise live ones are kept as they are. Returns how many will change.
	@discardableResult
	func start(_ list: Target, ordered: [T], restart: Bool) -> Int {
		let knownDead = held
		stopRun()
		let nothingLive = invalidated || !list.getSubscriptionsEnabled()
		invalidated = false
		held.removeAll()
		for item in ordered {
			let live = !nothingLive && knownDead[ObjectIdentifier(item)] == nil && list.isSubscribed(item)
			if live {
				if restart { queue.append((item, true)) }
			} else {
				if list.isSubscribed(item) { list.setSubscribed(item, false) }
				held[ObjectIdentifier(item)] = item
				queue.append((item, false))
			}
		}
		// held friends have no flag now, so turning the list on (or updating it for the caller's other flag changes)
		// sends nothing for them
		if !list.getSubscriptionsEnabled() {
			list.setSubscriptionsEnabled(true)
		} else {
			list.update()
		}
		let count = queue.count
		if queue.isEmpty { return 0 }
		target = list
		stopping = false
		generation += 1
		step(generation)
		return count
	}

	/// Unsubscribes the live friends of `ordered` a batch at a time. Their flags stay held, so list updates send
	/// nothing for them until the next `start`. The list itself stays on: turning it off would make the SDK send every
	/// unsubscribe once more.
	@discardableResult
	func stop(_ list: Target, ordered: [T]) -> Int {
		let knownDead = held
		stopRun()
		for item in ordered {
			if !list.getSubscriptionsEnabled() || invalidated || knownDead[ObjectIdentifier(item)] != nil || !list.isSubscribed(item) {
				// not live: nothing to send
				if list.isSubscribed(item) { list.setSubscribed(item, false) }
				held[ObjectIdentifier(item)] = item
			} else {
				queue.append((item, false))
			}
		}
		let count = queue.count
		if queue.isEmpty { return 0 }
		target = list
		stopping = true
		generation += 1
		step(generation)
		return count
	}

	/// The account stopped being registered or the network was lost: the SDK no longer sends anything for the list,
	/// and once registered again it would subscribe every flagged friend at once. Holds all of `ordered` back until
	/// the next `start`.
	func suspend(_ list: Target, ordered: [T]) {
		stopRun()
		invalidated = true
		if !list.getSubscriptionsEnabled() { return }
		for item in ordered {
			if list.isSubscribed(item) { list.setSubscribed(item, false) }
			held[ObjectIdentifier(item)] = item
		}
	}

	/// Gives every held flag back and forgets the run, for code about to set the flags itself.
	func release(_ list: Target?) {
		stopRun()
		if let list {
			for item in held.values { list.setSubscribed(item, true) }
		}
		held.removeAll()
	}

	private func stopRun() {
		generation += 1
		queue.removeAll()
		target = nil
	}

	private func step(_ gen: Int) {
		guard gen == generation, let list = target else { return }
		if stopping {
			var n = 0
			while n < batch && !queue.isEmpty {
				let item = queue.removeFirst().item
				list.setSubscribed(item, false)
				held[ObjectIdentifier(item)] = item
				n += 1
			}
			list.update()
			if queue.isEmpty {
				target = nil
				return
			}
		} else {
			if !list.isReady() {
				postDelayed(notReadyRetrySeconds) { [weak self] in self?.step(gen) }
				return
			}
			let current = Array(queue.prefix(batch))
			queue.removeFirst(current.count)
			let replaced = current.filter { $0.replace }
			if !replaced.isEmpty {
				for entry in replaced { list.setSubscribed(entry.item, false) }
				list.update()
			}
			for entry in current {
				list.setSubscribed(entry.item, true)
				held[ObjectIdentifier(entry.item)] = nil
			}
			list.update()
			if queue.isEmpty {
				target = nil
				return
			}
		}
		postDelayed(stepSeconds) { [weak self] in self?.step(gen) }
	}
}
