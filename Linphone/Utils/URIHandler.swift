/*
 * Copyright (c) 2010-2024 Belledonne Communications SARL.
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

class URIHandler {
	
	// Need to cover all Info.plist URL schemes.
	private static let callSchemes = ["sip", "sip-linphone", "linphone-sip", "tel", "callto"]
	private static let secureCallSchemes = ["sips", "sips-linphone", "linphone-sips"]
	private static let configurationSchemes = ["linphone-config"]
	/// Our share extension opens the app with shareScheme. linphone-message is still taken from older builds, but
	/// other Linphone apps register it too, so iOS may hand it to one of them instead.
	static let shareScheme = "com.acceleratenetworks.mobile.share"
	private static let sharedExtensionSchemes = [shareScheme, "linphone-message"]
	
	/// A tapped link in a message: an @mention (linphone-mention:) opens the contact here, in the app. Handed to iOS,
	/// it could open another Linphone app, which registers the same scheme. Other links (web, tel:) go to iOS.
	static func tappedLinkStaysInApp(_ url: URL) -> Bool {
		guard let scheme = url.scheme?.lowercased() else { return false }
		return mentionSchemes.contains(scheme)
	}
	
	/// For .environment(\.openURL) on message text
	static func openTappedLink(_ url: URL) -> OpenURLAction.Result {
		guard tappedLinkStaysInApp(url) else { return .systemAction }
		handleURL(url: url)
		return .handled
	}
	
	/// A link from our share extension (files, or text to start a conversation)
	static func isSharedExtensionURL(_ url: URL) -> Bool {
		guard let scheme = url.scheme?.lowercased() else { return false }
		return sharedExtensionSchemes.contains(scheme)
	}
	private static let mentionSchemes = ["linphone-mention"]

	private static var uriHandlerCoreDelegate: CoreDelegateStub?
	
	static func addCoreDelegate() {
		uriHandlerCoreDelegate = CoreDelegateStub(
			onCallStateChanged: { (_: Core, _: Call, state: Call.State, _: String) in
				if state == .Error {
					toast("Failed_uri_handler_call_failed")
					CoreContext.shared.removeCoreDelegateStub(delegate: uriHandlerCoreDelegate!)
				}
				if state == .End {
					CoreContext.shared.removeCoreDelegateStub(delegate: uriHandlerCoreDelegate!)
				}
			})
		CoreContext.shared.addCoreDelegateStub(delegate: uriHandlerCoreDelegate!)
	}
	
	static func handleURL(url: URL) {
		Log.info("[URIHandler] handleURL: \(url)")
		if let scheme = url.scheme {
			if secureCallSchemes.contains(scheme) {
				initiateCall(url: url, withScheme: "sips")
			} else if callSchemes.contains(scheme) {
				initiateCall(url: url, withScheme: "sip")
			} else if configurationSchemes.contains(scheme.lowercased()) {
				initiateConfiguration(url: url)
			} else if isSharedExtensionURL(url) {
				if url.host == shareComposeHost {
					processSharedText(url: url)
				} else {
					processReceivedFiles(url: url)
				}
			} else if tappedLinkStaysInApp(url) {
				openContact(url: url)
			} else if scheme == SingleSignOnManager.shared.ssoRedirectUri.scheme {
				continueSSO(url: url)
			} else {
				Log.error("[URIHandler] unhandled URL \(url) (check Info.plist)")
			}
		} else {
			Log.error("[URIHandler] invalid scheme for URL \(url)")
		}
	}
	
	/// The number in a tel: or callto: URL ("tel:+1-425-333-8358;phone-context=..." gives
	/// "+1-425-333-8358"), or nil for other schemes. It must reach LinphoneUtils.interpretUrl
	/// as a bare number: with a sip: scheme in front it isn't seen as a phone number at all.
	private static func phoneNumber(from url: URL) -> String? {
		guard let scheme = url.scheme?.lowercased(), scheme == "tel" || scheme == "callto" else {
			return nil
		}
		var number = url.resourceSpecifier
		if number.hasPrefix("//") {
			number = String(number.dropFirst(2))
		}
		number = number.removingPercentEncoding ?? number
		if let parameters = number.firstIndex(of: ";") {
			number = String(number[..<parameters])
		}
		return number.isEmpty ? nil : number
	}
	
	private static func initiateCall(url: URL, withScheme newScheme: String) {
		let typedNumber = phoneNumber(from: url)
		CoreContext.shared.doOnCoreQueue { core in
			if let target = typedNumber ?? url.withNewScheme(newScheme)?.absoluteString,
			   let address = LinphoneUtils.interpretUrl(core: core, url: target) {
				Log.info("[URIHandler] initiating call to address : \(address.asString())")
				addCoreDelegate()
				TelecomManager.shared.doCallWithCore(addr: address, isVideo: false, isConference: false)
			} else {
				Log.error("[URIHandler] unable to call with \(url.resourceSpecifier)")
				toast("Failed_uri_handler_bad_call_address")
			}
		}
	}
	
	private static func initiateConfiguration(url: URL) {
		if autoRemoteProvisioningOnConfigUriHandler() {
			guard let provisioningUrl = ProvisioningUrl.parse(url.absoluteString) else {
				Log.error("[URIHandler] couldn't parse \(url.absoluteString) into a valid remote provisioning URL")
				toast("Failed_remote_provisioning_bad_uri")
				return
			}
			CoreContext.shared.doOnCoreQueue { core in
				Log.info("[URIHandler] provisioning app with URL: \(provisioningUrl)")
				// CoreContext displays the outcome
				CoreContext.shared.applyRemoteProvisioning(core: core, url: provisioningUrl)
			}
		} else {
			Log.warn("[URIHandler] received configuration request, but automatic provisioning is disabled.")
		}
	}
	
	/// com.acceleratenetworks.mobile.share://compose?text=...: text or a link shared from another app (share extension)
	static let shareComposeHost = "compose"

	/// Opens New conversation with the number(s) of the shared text in the search, or the text itself. It never
	/// creates a conversation or sends anything: the user picks the conversation.
	private static func processSharedText(url: URL) {
		let text = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "text" })?.value ?? ""
		let compose = SharedText.compose(text)
		Log.info("[URIHandler] shared text: \(text.count) characters, search of \(compose.search.count), message text: \(compose.messageText?.count ?? 0)")
		DispatchQueue.main.async {
			SharedMainViewModel.shared.displayedConversation = nil
			SharedMainViewModel.shared.shareMessageText = compose.messageText
			SharedMainViewModel.shared.shareSearch = compose.search
		}
	}

	private static func processReceivedFiles(url: URL) {
		Log.info("[URIHandler] processing received files from URL: \(url.path)")
		
		var urlString = url.path
		if urlString.starts(with: "//") {
			urlString = String(urlString.dropFirst(2))
		}
		
		for urlFile in urlString.components(separatedBy: ",") {
			SharedMainViewModel.shared.fileUrlsToShare.append(urlFile)
		}
		
		SharedMainViewModel.shared.changeIndexView(indexViewInt: 2)
	}
	
	private static func openContact(url: URL) {
		Log.info("[URIHandler] open contact from URL: \(url.resourceSpecifier)")
		
		var urlString = url.resourceSpecifier
		if urlString.starts(with: "//") {
			urlString = String(urlString.dropFirst(2))
		}
		
		print("[URIHandler] urlStringurlString : \(urlString)")
		
		let friendIndex = ContactsManager.shared.avatarListModel.first(
			where: {$0.addresses.contains(where: {$0 == urlString})})
		
		if friendIndex != nil {
			SharedMainViewModel.shared.displayedConversation = nil
			SharedMainViewModel.shared.changeIndexView(indexViewInt: 0)
			withAnimation {
				SharedMainViewModel.shared.displayedFriend = friendIndex
			}
		}
	}
	
	private static func continueSSO(url: URL) {
		if let authorizationFlow = SingleSignOnManager.shared.currentAuthorizationFlow,
		   authorizationFlow.resumeExternalUserAgentFlow(with: url) {
			SingleSignOnManager.shared.currentAuthorizationFlow = nil
		}
	}
	
	private static func autoRemoteProvisioningOnConfigUriHandler() -> Bool {
		return AppServices.config.getBool(section: "app", key: "auto_apply_provisioning_config_uri_handler", defaultValue: true)
	}
	
	private static func toast(_ message: String) {
		DispatchQueue.main.async {
			ToastViewModel.shared.show(message)
		}
	}
}
