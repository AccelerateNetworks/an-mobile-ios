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

/// Stock Linphone configs, the linphone.org account assistant and older builds stored the linphone.org list server
/// (rls) and conference factories, in [sip] rls_uri, in each friend list's own RLS address (friends DB, which
/// provisioning never touches) and in account params. On a PBX account they only make the app SUBSCRIBE or INVITE
/// linphone.org through our proxy, which refuses to relay them. Dropped at every core start unless an account
/// really is on linphone.org. Mirrors `UpstreamServiceUris.kt` on Android.
enum UpstreamServiceUris {
	private static let upstreamDomain = "linphone.org"

	static func isUpstreamDomain(_ domain: String?) -> Bool {
		var d = (domain ?? "").trimmingCharacters(in: .whitespaces).lowercased()
		while d.hasSuffix(".") { d.removeLast() }
		return d == upstreamDomain || d.hasSuffix("." + upstreamDomain)
	}

	/// Host of a SIP URI such as "sips:rls@sip.linphone.org;transport=tls" or "<sip:host:5061>"; nil if none.
	static func sipUriDomain(_ uri: String?) -> String? {
		var s = (uri ?? "").trimmingCharacters(in: .whitespaces)
		if s.hasPrefix("<") { s.removeFirst() }
		s = s.trimmingCharacters(in: .whitespaces)
		if s.isEmpty { return nil }
		if let colon = s.firstIndex(of: ":"), ["sip", "sips"].contains(s[..<colon].lowercased()) {
			s = String(s[s.index(after: colon)...])
		}
		if let at = s.lastIndex(of: "@") { s = String(s[s.index(after: at)...]) }
		let host: String
		if s.hasPrefix("["), let close = s.firstIndex(of: "]") {
			host = String(s[...close])
		} else {
			host = String(s.prefix { $0 != ":" && $0 != ";" && $0 != ">" && $0 != "?" })
		}
		return host.isEmpty ? nil : host
	}

	/// Whether a service URI on `domain` should be dropped, given the identity domains of the accounts.
	static func shouldDrop(_ domain: String?, accountDomains: [String?]) -> Bool {
		return isUpstreamDomain(domain) && !accountDomains.contains { isUpstreamDomain($0) }
	}
}
