/*
 * Copyright (c) 2026 Accelerate Networks.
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
import SwiftUI

// Lab tools are compiled only into debug builds and into test builds made with AN_LAB_TOOLS (the TestFlight
// build scripts pass it); store builds from Xcode Cloud never contain them.
#if DEBUG || AN_LAB_TOOLS

enum AppBuildChannel {
	/// TestFlight installs carry a sandbox receipt; App Store installs do not. Debug builds count as test builds.
	static var isTestBuild: Bool {
#if DEBUG
		return true
#else
		return Bundle.main.appStoreReceiptURL?.lastPathComponent == "sandboxReceipt"
#endif
	}
}

/// Adds one extra SIP account (a lab PBX test extension) next to the provisioned ones, for testing only. Unlike the
/// assistant's third-party login it loads no default config, leaves the default account alone and asks for no push.
enum LabSipAccount {
	static func add(username: String, password: String, domain: String, proxy: String,
					completion: @escaping (String) -> Void) {
		CoreContext.shared.doOnCoreQueue { core in
			let result: String
			do {
				let user = username.trimmingCharacters(in: .whitespaces)
				let host = domain.trimmingCharacters(in: .whitespaces)
				guard !user.isEmpty, !host.isEmpty, !password.isEmpty else {
					DispatchQueue.main.async { completion("Username, password and domain are needed") }
					return
				}
				let identity = try Factory.Instance.createAddress(addr: "sip:\(user)@\(host)")
				if core.accountList.contains(where: { $0.params?.identityAddress?.weakEqual(address2: identity) == true }) {
					DispatchQueue.main.async { completion("sip:\(user)@\(host) is already added") }
					return
				}
				let params = try core.createAccountParams()
				try params.setIdentityaddress(newValue: identity)
				var proxyText = proxy.trimmingCharacters(in: .whitespaces)
				if proxyText.isEmpty { proxyText = "sip:\(host)" }
				if !proxyText.hasPrefix("sip:") && !proxyText.hasPrefix("sips:") { proxyText = "sip:" + proxyText }
				let server = try Factory.Instance.createAddress(addr: proxyText)
				if proxyText.hasPrefix("sips:") {
					try server.setTransport(newValue: .Tls)
				}
				try params.setServeraddress(newValue: server)
				try params.setRoutesaddresses(newValue: [server])
				params.registerEnabled = true
				params.pushNotificationAllowed = false
				params.remotePushNotificationAllowed = false
				let auth = try Factory.Instance.createAuthInfo(username: user, userid: "", passwd: password, ha1: "",
															   realm: "", domain: host)
				let account = try core.createAccount(params: params)
				core.addAuthInfo(info: auth)
				try core.addAccount(account: account)
				Log.info("[LabSipAccount] Added sip:\(user)@\(host) via \(proxyText)")
				result = "Added sip:\(user)@\(host). Make it the default account to call from it."
			} catch {
				Log.error("[LabSipAccount] Cannot add the account: \(error)")
				result = "Could not add the account: \(error)"
			}
			DispatchQueue.main.async { completion(result) }
		}
	}
}

/// Developer settings, test builds only: add a lab SIP account by hand.
struct LabSipAccountSection: View {
	@State private var username = ""
	@State private var password = ""
	// Our lab PBX's defaults; any value can be typed over.
	@State private var domain = "lab-a.pbx-lab.test"
	@State private var proxy = "sips:flexisip.beta.callpipe.com:5061"
	@State private var status = ""
	@State private var autopilot = false

	var body: some View {
		VStack(alignment: .leading, spacing: 10) {
			Text("Add a lab SIP account (test builds only)")
				.default_text_style_700(styleSize: 15)
			field("Username", text: $username)
			SecureField("Password", text: $password)
				.textInputAutocapitalization(.never)
				.autocorrectionDisabled()
				.modifier(LabFieldStyle())
			field("Domain", text: $domain)
			field("Proxy, e.g. sips:proxy.example.com:5061", text: $proxy)
			Button {
				status = "Adding\u{2026}"
				LabSipAccount.add(username: username, password: password, domain: domain, proxy: proxy) { message in
					status = message
					if message.hasPrefix("Added") { password = "" }
				}
			} label: {
				Text("Add account")
					.default_text_style_white_600(styleSize: 15)
					.frame(maxWidth: .infinity, alignment: .center)
			}
			.padding(.horizontal, 20)
			.padding(.vertical, 10)
			.background(Color.orangeMain500)
			.cornerRadius(60)
			Toggle("Call assist lab autopilot", isOn: Binding(get: { autopilot }, set: { on in
				autopilot = on
				CoreContext.shared.doOnCoreQueue { core in
					core.config?.setBool(section: CallAssistProtocol.configSection, key: CallAssistManager.autopilotKey, value: on)
				}
			}))
			.default_text_style_700(styleSize: 15)
			Text("Starts call assist when a call connects, presses the first menu button once and turns Hold For Me on after 35 s, for tests on a phone nobody is holding. Needs Call assist on in Advanced settings.")
				.default_text_style(styleSize: 13)
			Text("The tunnel carries every account to the production proxy: set the tunnel mode to Disabled while a lab account is in use.")
				.default_text_style(styleSize: 13)
			if !status.isEmpty {
				Text(status)
					.default_text_style(styleSize: 14)
			}
		}
		.onAppear { loadAutopilot() }
	}

	private func loadAutopilot() {
		CoreContext.shared.doOnCoreQueue { core in
			let on = core.config?.getBool(section: CallAssistProtocol.configSection, key: CallAssistManager.autopilotKey, defaultValue: false) ?? false
			DispatchQueue.main.async { autopilot = on }
		}
	}

	private func field(_ title: String, text: Binding<String>) -> some View {
		TextField(title, text: text)
			.textInputAutocapitalization(.never)
			.autocorrectionDisabled()
			.modifier(LabFieldStyle())
	}
}

private struct LabFieldStyle: ViewModifier {
	func body(content: Self.Content) -> some View {
		content
			.font(.system(size: 15))
			.frame(height: 25)
			.padding(.horizontal, 20)
			.padding(.vertical, 12)
			.overlay(
				RoundedRectangle(cornerRadius: 60)
					.inset(by: 0.5)
					.stroke(Color.gray200, lineWidth: 1)
			)
	}
}

#endif
