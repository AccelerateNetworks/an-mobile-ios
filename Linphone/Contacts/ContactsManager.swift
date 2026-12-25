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

final class ContactsManager: ObservableObject {
	
	static let TAG = "[ContactsManager]"
	
	static let shared = ContactsManager()
	
	private var coreContext = CoreContext.shared
	
	private let nativeAddressBookFriendList = "Native address-book"
	let linphoneAddressBookFriendList = "Linphone address-book"
    let tempRemoteAddressBookFriendList = "TempRemoteDirectoryContacts address-book"
	
	var friendList: FriendList?
	var linphoneFriendList: FriendList?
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
	@Published var avatarListModel: [ContactAvatarModel] = [] {
		didSet {
			setupSubscriptions()
		}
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
					let keys = [CNContactEmailAddressesKey, CNContactPhoneNumbersKey,
								CNContactFamilyNameKey, CNContactGivenNameKey, CNContactNicknameKey,
								CNContactPostalAddressesKey, CNContactIdentifierKey,
								CNInstantMessageAddressUsernameKey, CNContactInstantMessageAddressesKey,
								CNContactOrganizationNameKey, CNContactImageDataAvailableKey, CNContactImageDataKey, CNContactThumbnailImageDataKey]
					
					let request = CNContactFetchRequest(keysToFetch: keys as [CNKeyDescriptor])
					
					let dispatchGroup = DispatchGroup()
					
					do {
						try store.enumerateContacts(with: request, usingBlock: { (contact, _) in
							
							dispatchGroup.enter()
							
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
							
							let imageThumbnail = UIImage(data: contact.thumbnailImageData ?? Data())
							if let image = imageThumbnail {
								self.saveImage(
									image: image,
									name: contact.givenName + contact.familyName,
									prefix: "",
									contact: newContact, linphoneFriend: self.nativeAddressBookFriendList, existingFriend: nil) {
										dispatchGroup.leave()
									}
							} else {
								let image = self.textToImage(firstName: contact.givenName, lastName: contact.familyName)
								self.saveImage(
									image: image,
									name: contact.givenName + contact.familyName,
									prefix: "-default",
									contact: newContact, linphoneFriend: self.nativeAddressBookFriendList, existingFriend: nil) {
										dispatchGroup.leave()
									}
							}
						})
						
						dispatchGroup.notify(queue: .main) {
							self.addFriendListDelegate()
							self.addCoreDelegate(core: core)
							MagicSearchSingleton.shared.searchForContacts()
						}
					} catch let error {
						print("\(#function) - Failed to enumerate contact", error)
						self.addFriendListDelegate()
						self.addCoreDelegate(core: core)
						MagicSearchSingleton.shared.searchForContacts()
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
	
	func textToImage(firstName: String?, lastName: String?, organization: String? = nil) -> UIImage {
		let firstParts = firstName?
			.split(separator: " ")
			.map(String.init) ?? []

		let firstInitial = firstParts.first?.first.map(String.init) ?? ""
		let secondInitial = firstParts.count > 1 ? firstParts[1].first.map(String.init) ?? "" : ""

		let lastInitial = lastName?.first.map(String.init) ?? ""
		let organizationInitial = organization?.split(separator: " ").first?.first.map(String.init) ?? ""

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
						let labelDrop = String(phone.numLabel.dropFirst(4).dropLast(4))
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
				
				// Notify completion safely
				completion(friend)
			} catch {
				print("saveFriend - Failed to save friend:", error)
				completion(nil)
			}
		}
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
	
	func getFriendWithAddress(address: Address?) -> Friend? {
		guard let address = address, let clonedAddress = address.clone() else {
			return nil
		}
		
		clonedAddress.clean()
		let sipUri = clonedAddress.asStringUriOnly()
		
		let core = CoreContext.shared.mCore
		let account = core?.defaultAccount
		
		let normalizedIncoming = address.username.flatMap {
			account?.normalizePhoneNumber(username: $0)
		}
		
		// Calls arrive as +14253338358, texts as 14253338358 and contacts hold whatever was typed,
		// so an exact match misses the contact for one of them (android #36)
		let incomingUsername = address.username ?? ""
		let incomingDomain = address.domain?.lowercased()
		let incomingVariants = LinphoneUtils.nanpPhoneNumberVariants(incomingUsername)

		func matches(_ friend: Friend) -> Bool {

			// The username itself is compared too: a contact may hold the number under the other scheme (sips:)
			let sipMatch = friend.addresses.contains {
				$0.asStringUriOnly() == sipUri
				|| (!incomingUsername.isEmpty && $0.domain?.lowercased() == incomingDomain
					&& ($0.username == incomingUsername || incomingVariants.contains($0.username ?? "")))
			}
			
			let phoneMatch = friend.phoneNumbers.contains { phone in
				guard
					let normalizedIncoming,
					!normalizedIncoming.isEmpty,
					let normalized = account?.normalizePhoneNumber(username: phone),
					!normalized.isEmpty
				else {
					return LinphoneUtils.phoneNumbersMatch(phone, incomingUsername)
				}
				return normalized == normalizedIncoming || LinphoneUtils.phoneNumbersMatch(phone, incomingUsername)
			}
			return sipMatch || phoneMatch
		}
		
		var friend: Friend?
		
		// Friend list
		if let friendList = self.friendList {
			friend = friendList.friends.first(where: matches)
		}
		
		// Linphone friend list
		if friend == nil, let linphoneFriendList = self.linphoneFriendList {
			friend = linphoneFriendList.friends.first(where: matches)
		}
		
		// Temp remote friend list
		if friend == nil, let tempRemoteFriendList = self.tempRemoteFriendList {
			friend = tempRemoteFriendList.friends.first(where: matches)
		}
		
		// CardDAV lists
		if friend == nil, let core {
			for list in core.friendsLists where list.type == .CardDAV {
				friend = list.friends.first(where: matches)
				if friend != nil {
					break
				}
			}
		}
		
		return friend
	}
	
	func getFriendWithAddressInCoreQueue(address: Address?, completion: @escaping (Friend?) -> Void) {
		self.coreContext.doOnCoreQueue { _ in
			completion(self.getFriendWithAddress(address: address))
		}
	}
	
	func addFriendListDelegate() {
		self.coreContext.doOnCoreQueue { core in
			core.friendListSubscriptionEnabled = true
			
			core.friendsLists.forEach { friendList in
				friendList.updateSubscriptions()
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
				},
				onContactDeleted: { (friendList: FriendList, linphoneFriend: Friend) in
					Log.info("\(ContactsManager.TAG) FriendListDelegateStub onContactDeleted")
				},
				onContactUpdated: { (friendList: FriendList, newFriend: Friend, oldFriend: Friend) in
					Log.info("\(ContactsManager.TAG) FriendListDelegateStub onContactUpdated")
				},
				onSyncStatusChanged: { (friendList: FriendList, status: FriendList.SyncStatus?, message: String?) in
					Log.info("\(ContactsManager.TAG) FriendListDelegateStub onSyncStatusChanged \(friendList.displayName ?? "No Display Name") -- Status: \(status != nil ? String(describing: status!) : "No Status")")
					if status == .Successful {
						if friendList.type == .VCard4 {
							self.deduplicateProvisionedFriendLists(core: core, preferredKeep: friendList)
							self.enableDirectoryPresenceSubscriptions(friendList: friendList, core: core)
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
			
			self.deduplicateProvisionedFriendLists(core: core)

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
				onFriendListCreated: { (_: Core, friendList: FriendList) in
					Log.info("\(ContactsManager.TAG) Friend list \(friendList.displayName) created")
					if self.friendListDelegate != nil {
						friendList.addDelegate(delegate: self.friendListDelegate!)
					}
				}, onFriendListRemoved: { (_: Core, friendList: FriendList) in
					Log.info("\(ContactsManager.TAG) Friend list \(friendList.displayName) removed")
					if self.friendListDelegate != nil {
						friendList.removeDelegate(delegate: self.friendListDelegate!)
					}
				}, onDefaultAccountChanged: { (delegateCore: Core, _: Account?) in
					Log.info("\(ContactsManager.TAG) Default account changed, update all contacts' model showTrust value")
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
	
	func enableDirectoryPresenceSubscriptions(friendList: FriendList, core: Core) {
		guard let homeDomain = (core.defaultAccount ?? core.accountList.first)?.params?.domain else { return }
		var changed = false
		friendList.friends.forEach { friend in
			if !friend.subscribesEnabled && friend.addresses.contains(where: { $0.domain == homeDomain }) {
				friend.edit()
				try? friend.setSubscribesenabled(newValue: true)
				friend.done()
				changed = true
			}
		}
		if changed {
			friendList.subscriptionsEnabled = true
			friendList.updateSubscriptions()
			Log.info("\(ContactsManager.TAG) Enabled presence subscriptions for directory extensions on [\(homeDomain)]")
		}
	}

	func updateSubscriptionsLinphoneList() {
		self.coreContext.doOnCoreQueue { _ in
			if let linphoneFL = self.linphoneFriendList {
				linphoneFL.updateSubscriptions()
			}
		}
	}
	
	func deduplicateProvisionedFriendLists(core: Core, preferredKeep: FriendList? = nil) {
		let lists = core.friendsLists
		guard lists.count > 1 else { return }
		let activeProvisionedUri = core.config?.getString(section: "misc", key: "contacts-vcard-list", defaultString: "") ?? ""
		var preferredIdx: Int?
		let preferredPtr = preferredKeep?.getCobject
		let descriptors = lists.enumerated().map { idx, fl -> ContactDeduplicator.FriendListDescriptor in
			if let p = preferredPtr, fl.getCobject == p {
				preferredIdx = idx
			}
			let name = fl.displayName ?? ""
			let isBuiltIn = name == self.nativeAddressBookFriendList
				|| name == self.linphoneAddressBookFriendList
				|| name == self.tempRemoteAddressBookFriendList
				|| fl.type == .ApplicationCache
			return ContactDeduplicator.FriendListDescriptor(
				index: idx,
				displayName: name,
				uri: fl.uri ?? "",
				isVCard4Directory: fl.type == .VCard4,
				isProtectedBuiltIn: isBuiltIn,
				friendCount: fl.friends.count
			)
		}
		let toRemove = ContactDeduplicator.selectStaleOrDuplicateVCard4ListsToRemove(
			descriptors,
			activeProvisionedUri: activeProvisionedUri,
			preferredKeepIndex: preferredIdx
		)
		guard !toRemove.isEmpty else { return }
		for idx in toRemove.reversed() {
			let dup = lists[idx]
			Log.warn("\(ContactsManager.TAG) Removing stale/duplicate provisioned VCard4 friend list [\(dup.displayName ?? "")] with URI [\(dup.uri ?? "")] (an-mobile-android#39 parity)")
			if let delegate = self.friendListDelegate {
				dup.removeDelegate(delegate: delegate)
			}
			core.removeFriendList(list: dup)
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

/// Pure contact & provisioned VCard4 friend-list deduplication helpers (an-mobile-android#39 cross-platform parity).
///
/// Collapses stale/duplicate provisioned VCard4 friend lists (leaving user-configured CardDAV lists
/// untouched) and O(n) name-bucketed duplicate contact search results without silently dropping any
/// phone number or SIP address.
enum ContactDeduplicator {
	struct FriendListDescriptor {
		let index: Int
		let displayName: String
		let uri: String
		let isVCard4Directory: Bool
		let isProtectedBuiltIn: Bool
		let friendCount: Int
	}

	struct ContactCandidate {
		let index: Int
		let nativePointer: Int
		let displayName: String
		let phoneNumbers: [String]
		let sipUris: [String]
		let isNative: Bool
		let isReadOnly: Bool
		let isStarred: Bool
	}

	private static func isValidNanp11(_ value: String) -> Bool {
		guard value.count == 11, value.first == "1" else { return false }
		let chars = Array(value)
		guard chars.allSatisfy({ $0.isASCII && $0.isNumber }) else { return false }
		return chars[1] >= "2" && chars[1] <= "9" && chars[4] >= "2" && chars[4] <= "9"
	}

	static func selectStaleOrDuplicateVCard4ListsToRemove(
		_ lists: [FriendListDescriptor],
		activeProvisionedUri: String = "",
		preferredKeepIndex: Int? = nil
	) -> [Int] {
		let vcardLists = lists.filter { !$0.isProtectedBuiltIn && $0.isVCard4Directory }
		guard vcardLists.count > 1 else { return [] }

		let activeTrimmed = activeProvisionedUri.trimmingCharacters(in: .whitespacesAndNewlines)
		var toRemove = Set<Int>()

		if !activeTrimmed.isEmpty {
			let matchingActive = vcardLists.filter {
				$0.uri.trimmingCharacters(in: .whitespacesAndNewlines) == activeTrimmed
					|| $0.displayName.trimmingCharacters(in: .whitespacesAndNewlines) == activeTrimmed
			}
			if !matchingActive.isEmpty {
				let activeIndices = Set(matchingActive.map { $0.index })
				for item in vcardLists where !activeIndices.contains(item.index) {
					toRemove.insert(item.index)
				}
				if matchingActive.count > 1 {
					let winner = pickFriendListWinner(matchingActive, preferredKeepIndex: preferredKeepIndex)
					for item in matchingActive where item.index != winner.index {
						toRemove.insert(item.index)
					}
				}
				return toRemove.sorted()
			}
		}

		var grouped: [String: [FriendListDescriptor]] = [:]
		var order: [String] = []
		for item in vcardLists {
			let uriTrim = item.uri.trimmingCharacters(in: .whitespacesAndNewlines)
			let key = uriTrim.isEmpty ? item.displayName.trimmingCharacters(in: .whitespacesAndNewlines) : uriTrim
			guard !key.isEmpty else { continue }
			if grouped[key] == nil {
				order.append(key)
			}
			grouped[key, default: []].append(item)
		}
		for key in order {
			guard let group = grouped[key], group.count > 1 else { continue }
			let winner = pickFriendListWinner(group, preferredKeepIndex: preferredKeepIndex)
			for item in group where item.index != winner.index {
				toRemove.insert(item.index)
			}
		}
		return toRemove.sorted()
	}

	private static func pickFriendListWinner(
		_ group: [FriendListDescriptor],
		preferredKeepIndex: Int?
	) -> FriendListDescriptor {
		if let preferredIdx = preferredKeepIndex,
		   let preferred = group.first(where: { $0.index == preferredIdx }) {
			return preferred
		}
		var best = group[0]
		for i in 1..<group.count {
			let cand = group[i]
			if cand.friendCount > best.friendCount
				|| (cand.friendCount == best.friendCount && cand.index < best.index) {
				best = cand
			}
		}
		return best
	}

	static func normalizeName(_ raw: String) -> String {
		let parts = raw.trimmingCharacters(in: .whitespacesAndNewlines)
			.components(separatedBy: .whitespacesAndNewlines)
			.filter { !$0.isEmpty }
		return parts.joined(separator: " ").lowercased()
	}

	static func normalizeEndpoints(phoneNumbers: [String], sipUris: [String]) -> Set<String> {
		var out = Set<String>()
		for raw in phoneNumbers {
			let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
			guard !trimmed.isEmpty else { continue }
			let canonical = WireNumberCanonicalizer.canonicalWire(trimmed)
			if isValidNanp11(canonical) {
				out.insert("tel:\(canonical)")
			} else {
				let stripped = trimmed.filter { $0.isNumber || $0 == "+" }
				out.insert("tel:\(stripped.isEmpty ? trimmed.lowercased() : stripped)")
			}
		}
		for raw in sipUris {
			var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
			guard !s.isEmpty else { continue }
			let lower = s.lowercased()
			if lower.hasPrefix("sips:") {
				s = String(s.dropFirst(5))
			} else if lower.hasPrefix("sip:") {
				s = String(s.dropFirst(4))
			}
			if let semi = s.firstIndex(of: ";") {
				s = String(s[..<semi])
			}
			if let q = s.firstIndex(of: "?") {
				s = String(s[..<q])
			}
			s = s.trimmingCharacters(in: .whitespacesAndNewlines)
			guard !s.isEmpty else { continue }

			if let at = s.firstIndex(of: "@") {
				let userRaw = String(s[..<at]).trimmingCharacters(in: .whitespacesAndNewlines)
				let domain = String(s[s.index(after: at)...]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
				let userCanon = WireNumberCanonicalizer.canonicalWire(userRaw)
				if isValidNanp11(userCanon) {
					out.insert("tel:\(userCanon)")
				} else {
					out.insert("sip:\(userRaw.lowercased())@\(domain)")
				}
			} else {
				let canon = WireNumberCanonicalizer.canonicalWire(s)
				if isValidNanp11(canon) {
					out.insert("tel:\(canon)")
				} else {
					out.insert("sip:\(s.lowercased())")
				}
			}
		}
		return out
	}

	static func deduplicateIndices(_ candidates: [ContactCandidate]) -> [Int] {
		guard candidates.count > 1 else {
			return candidates.map { $0.index }
		}

		final class Entry {
			let candidate: ContactCandidate
			let normName: String
			let endpoints: Set<String>
			let hasSipUri: Bool
			var alive: Bool = true

			init(candidate: ContactCandidate, normName: String, endpoints: Set<String>, hasSipUri: Bool) {
				self.candidate = candidate
				self.normName = normName
				self.endpoints = endpoints
				self.hasSipUri = hasSipUri
			}
		}

		var entries: [Entry] = []
		entries.reserveCapacity(candidates.count)
		var seenPointers = Set<Int>()
		var byName: [String: [Entry]] = [:]

		for cand in candidates {
			if cand.nativePointer != 0 && !seenPointers.insert(cand.nativePointer).inserted {
				continue
			}
			let normName = normalizeName(cand.displayName)
			let endpoints = normalizeEndpoints(phoneNumbers: cand.phoneNumbers, sipUris: cand.sipUris)
			let entry = Entry(
				candidate: cand,
				normName: normName,
				endpoints: endpoints,
				hasSipUri: cand.sipUris.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
			)

			if normName.isEmpty {
				entries.append(entry)
				continue
			}

			var bucket = byName[normName] ?? []
			var subsumedByExisting = false
			var toKill: [Entry] = []

			for existing in bucket where existing.alive {
				if !canCollapseByEndpoints(existing.candidate, existing.endpoints, cand, endpoints) {
					continue
				}
				if isBetterWinner(
					entry.endpoints, entry.candidate, entry.hasSipUri,
					existing.endpoints, existing.candidate, existing.hasSipUri
				) {
					toKill.append(existing)
				} else {
					subsumedByExisting = true
					break
				}
			}

			if !subsumedByExisting {
				for dead in toKill {
					dead.alive = false
				}
				bucket.removeAll { !$0.alive }
				bucket.append(entry)
				byName[normName] = bucket
				entries.append(entry)
			}
		}

		return entries.compactMap { $0.alive ? $0.candidate.index : nil }
	}

	private static func canCollapseByEndpoints(
		_ a: ContactCandidate, _ aEndpoints: Set<String>,
		_ b: ContactCandidate, _ bEndpoints: Set<String>
	) -> Bool {
		if a.isNative && b.isNative {
			return false
		}
		if aEndpoints.isEmpty && bEndpoints.isEmpty {
			return true
		}
		if aEndpoints.isEmpty || bEndpoints.isEmpty {
			return false
		}
		return aEndpoints.isSuperset(of: bEndpoints) || bEndpoints.isSuperset(of: aEndpoints)
	}

	private static func isBetterWinner(
		_ challengerEndpoints: Set<String>, _ challenger: ContactCandidate, _ challengerHasSip: Bool,
		_ incumbentEndpoints: Set<String>, _ incumbent: ContactCandidate, _ incumbentHasSip: Bool
	) -> Bool {
		if challengerEndpoints.count != incumbentEndpoints.count {
			return challengerEndpoints.count > incumbentEndpoints.count
		}
		if challenger.isStarred != incumbent.isStarred {
			return challenger.isStarred
		}
		if challengerHasSip != incumbentHasSip {
			return challengerHasSip
		}
		if challenger.isReadOnly != incumbent.isReadOnly {
			return !challenger.isReadOnly
		}
		return false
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
