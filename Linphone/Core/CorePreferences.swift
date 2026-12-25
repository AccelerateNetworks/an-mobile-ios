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

class CorePreferences: ObservableObject {

	private let config: Config

	/// Guards the cached values below: SwiftUI reads them on the main thread while reloadFromConfig()
	/// rewrites them on the core queue.
	private let cacheLock = NSLock()
	private var _onlyAllowEarpieceDuringCall: Bool
	private var _hideSipAddresses: Bool
	private var _suppressSipAddresses: Bool
	private var _importNativeContacts: Bool
	private var _importNativeContactsChosenByUser: Bool
	private var _showDeveloperSettings: Bool
	private var _disableCallRecordings: Bool
	private var _disableChatFeature: Bool
	private var _disableAddContact: Bool
	private var _hideContactEdition: Bool
	private var _friendListInWhichStoreNewlyCreatedFriends: String
	private var _defaultDomain: String
	private var _themeAboutPictureUrl: String?

	init(config: Config) {
		self.config = config
		self._onlyAllowEarpieceDuringCall = config.getBool(section: "ui", key: "only_allow_earpiece_during_call", defaultValue: false)
		self._hideSipAddresses = config.getBool(section: "ui", key: "hide_sip_addresses", defaultValue: true)
		self._suppressSipAddresses = config.getBool(section: "ui", key: "suppress_sip_addresses", defaultValue: false)
		self._importNativeContacts = config.getBool(section: "app", key: "import_native_contacts", defaultValue: true)
		self._importNativeContactsChosenByUser = config.getBool(section: "app", key: "import_native_contacts_chosen_by_user", defaultValue: false)
		self._showDeveloperSettings = config.getBool(section: "ui", key: "show_developer_settings", defaultValue: false)
		self._disableCallRecordings = config.getBool(section: "ui", key: "disable_call_recordings_feature", defaultValue: false)
		self._disableChatFeature = config.getBool(section: "ui", key: "disable_chat_feature", defaultValue: false)
		self._disableAddContact = config.getBool(section: "ui", key: "disable_add_contact", defaultValue: false)
		self._hideContactEdition = config.getBool(section: "ui", key: "hide_contact_edition", defaultValue: false)
		self._friendListInWhichStoreNewlyCreatedFriends = config.getString(section: "app", key: "friend_list_to_store_newly_created_contacts", defaultString: "Linphone address-book")
		self._defaultDomain = config.getString(section: "app", key: "default_domain", defaultString: "sip.linphone.org")
		self._themeAboutPictureUrl = config.getString(section: "ui", key: "theme_about_picture_url", defaultString: nil)
	}

	func reloadFromConfig() {
		let onlyAllowEarpieceDuringCall = config.getBool(section: "ui", key: "only_allow_earpiece_during_call", defaultValue: false)
		let hideSipAddresses = config.getBool(section: "ui", key: "hide_sip_addresses", defaultValue: true)
		let suppressSipAddresses = config.getBool(section: "ui", key: "suppress_sip_addresses", defaultValue: false)
		let importNativeContacts = config.getBool(section: "app", key: "import_native_contacts", defaultValue: true)
		let importNativeContactsChosenByUser = config.getBool(section: "app", key: "import_native_contacts_chosen_by_user", defaultValue: false)
		let showDeveloperSettings = config.getBool(section: "ui", key: "show_developer_settings", defaultValue: false)
		let disableCallRecordings = config.getBool(section: "ui", key: "disable_call_recordings_feature", defaultValue: false)
		let disableChatFeature = config.getBool(section: "ui", key: "disable_chat_feature", defaultValue: false)
		let disableAddContact = config.getBool(section: "ui", key: "disable_add_contact", defaultValue: false)
		let hideContactEdition = config.getBool(section: "ui", key: "hide_contact_edition", defaultValue: false)
		let friendListInWhichStoreNewlyCreatedFriends = config.getString(section: "app", key: "friend_list_to_store_newly_created_contacts", defaultString: "Linphone address-book")
		let defaultDomain = config.getString(section: "app", key: "default_domain", defaultString: "sip.linphone.org")
		let themeAboutPictureUrl = config.getString(section: "ui", key: "theme_about_picture_url", defaultString: nil)
		locked {
			_onlyAllowEarpieceDuringCall = onlyAllowEarpieceDuringCall
			_hideSipAddresses = hideSipAddresses
			_suppressSipAddresses = suppressSipAddresses
			_importNativeContacts = importNativeContacts
			_importNativeContactsChosenByUser = importNativeContactsChosenByUser
			_showDeveloperSettings = showDeveloperSettings
			_disableCallRecordings = disableCallRecordings
			_disableChatFeature = disableChatFeature
			_disableAddContact = disableAddContact
			_hideContactEdition = hideContactEdition
			_friendListInWhichStoreNewlyCreatedFriends = friendListInWhichStoreNewlyCreatedFriends
			_defaultDomain = defaultDomain
			_themeAboutPictureUrl = themeAboutPictureUrl
		}
	}

	private func locked<T>(_ body: () -> T) -> T {
		cacheLock.lock()
		defer { cacheLock.unlock() }
		return body()
	}
	
	var acceptEarlyMedia: Bool {
		get {
			config.getBool(section: "sip", key: "incoming_calls_early_media", defaultValue: false)
		}
		set {
			config.setBool(section: "sip", key: "incoming_calls_early_media", value: newValue)
		}
	}
	
	var allowOutgoingEarlyMedia: Bool {
		get {
			config.getBool(section: "sip", key: "real_early_media", defaultValue: false)
		}
		set {
			config.setBool(section: "sip", key: "real_early_media", value: newValue)
		}
	}
	
	var automaticallyStartCallRecording: Bool {
		get {
			config.getBool(section: "app", key: "auto_start_call_record", defaultValue: false)
		}
		set {
			config.setBool(section: "app", key: "auto_start_call_record", value: newValue)
		}
	}
	
	var changeMainColorAllowed: Bool {
		get {
			config.getBool(section: "ui", key: "change_main_color_allowed", defaultValue: false)
		}
		set {
			config.setBool(section: "ui", key: "change_main_color_allowed", value: newValue)
		}
	}
	
	static let anUpdateCheckServerUrl = "https://acceleratenetworks.sip.callpipe.com/app/linphone"

	private static let legacyUpstreamUpdateCheckHosts: Set<String> = [
		"www.linphone.org",
		"download.linphone.org"
	]

	/// Returns true when `raw` matches a stock Belledonne update-check root URL
	/// (`http(s)://(www|download).linphone.org/releases[/]`, case-insensitive),
	/// while rejecting near-misses (subpaths, other hosts), custom URLs, and empty strings.
	static func shouldMigrateLegacyUpdateCheckServerUrl(_ raw: String) -> Bool {
		let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !trimmed.isEmpty, let components = URLComponents(string: trimmed) else {
			return false
		}
		guard let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
			return false
		}
		guard let host = components.host?.lowercased(), legacyUpstreamUpdateCheckHosts.contains(host) else {
			return false
		}
		guard components.query == nil, components.fragment == nil else {
			return false
		}
		let normalizedPath = components.path.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
		return normalizedPath == "releases"
	}

	/// Replaces stock Belledonne update-check URLs left behind by 5.x installs with Accelerate
	/// Networks' update server (#29 / #8), matching Android (`CoreContext.kt`).
	/// Absent/empty keys and custom provisioned/MDM URLs stay untouched.
	@discardableResult
	static func migrateLegacyUpdateCheckServerUrl(config: Config) -> Bool {
		let raw = config.getString(section: "misc", key: "version_check_url_root", defaultString: "")
		guard shouldMigrateLegacyUpdateCheckServerUrl(raw) else {
			return false
		}
		config.setString(section: "misc", key: "version_check_url_root", value: anUpdateCheckServerUrl)
		return true
	}

	/// Returns true when a SIP RLS URI targets Belledonne's `sip.linphone.org` presence server (#8).
	/// Handles user@host, userless (`sips:sip.linphone.org`), and `<...>` / display-name forms.
	static func isLegacyBelledonneRlsUri(_ raw: String) -> Bool {
		var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
		if let lt = s.firstIndex(of: "<"), let gt = s.lastIndex(of: ">"), lt < gt {
			s = String(s[s.index(after: lt)..<gt]).trimmingCharacters(in: .whitespacesAndNewlines)
		}
		guard s.hasPrefix("sip:") || s.hasPrefix("sips:") else {
			return false
		}
		let withoutScheme = s.hasPrefix("sips:") ? String(s.dropFirst(5)) : String(s.dropFirst(4))
		let beforeParams = withoutScheme.split(separator: ";", maxSplits: 1).first.map(String.init) ?? withoutScheme
		let hostPort: String
		if let atIdx = beforeParams.lastIndex(of: "@") {
			hostPort = String(beforeParams[beforeParams.index(after: atIdx)...])
		} else {
			hostPort = beforeParams
		}
		let host = hostPort.split(separator: ":", maxSplits: 1).first.map(String.init) ?? hostPort
		return host == "sip.linphone.org"
	}

	/// Returns true when `[account_creator] url` points at Belledonne's `subscribe.linphone.org` (#8).
	static func isLegacyBelledonneAccountCreatorUrl(_ raw: String) -> Bool {
		let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !trimmed.isEmpty, let components = URLComponents(string: trimmed) else {
			return false
		}
		guard let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
			return false
		}
		return components.host?.lowercased() == "subscribe.linphone.org"
	}

	/// Returns true when `[ui] contacts_filter` is still the stock `sip.linphone.org` default (#8).
	static func isLegacyBelledonneContactsFilter(_ raw: String) -> Bool {
		raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "sip.linphone.org"
	}

	/// Clears stock Belledonne phone-home defaults (`[sip] rls_uri`, `[account_creator] url`,
	/// `[ui] contacts_filter`) without touching custom provisioned or MDM values (#8).
	@discardableResult
	static func clearLegacyBelledonneServerDefaults(config: Config) -> Bool {
		var changed = false
		let rlsUri = config.getString(section: "sip", key: "rls_uri", defaultString: "")
		if isLegacyBelledonneRlsUri(rlsUri) {
			config.setString(section: "sip", key: "rls_uri", value: "")
			changed = true
		}
		let accountCreatorUrl = config.getString(section: "account_creator", key: "url", defaultString: "")
		if isLegacyBelledonneAccountCreatorUrl(accountCreatorUrl) {
			config.setString(section: "account_creator", key: "url", value: "")
			changed = true
		}
		let contactsFilter = config.getString(section: "ui", key: "contacts_filter", defaultString: "")
		if isLegacyBelledonneContactsFilter(contactsFilter) {
			config.setString(section: "ui", key: "contacts_filter", value: "")
			changed = true
		}
		return changed
	}

	/// Matches Android (`HelpViewModel.kt`): the "Check for update" button is shown only when a
	/// non-empty update check server URL is configured.
	static func isUpdateCheckEnabled(url: String) -> Bool {
		!url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
	}

	var checkForUpdateServerUrl: String {
		get {
			let raw = config.getString(section: "misc", key: "version_check_url_root", defaultString: "")
			return safeString(raw, defaultValue: "")
		}
		set {
			config.setString(section: "misc", key: "version_check_url_root", value: newValue)
		}
	}
	
	var conditionsAndPrivacyPolicyAccepted: Bool {
		get {
			config.getBool(section: "app", key: "read_and_agree_terms_and_privacy", defaultValue: false)
		}
		set {
			config.setBool(section: "app", key: "read_and_agree_terms_and_privacy", value: newValue)
		}
	}
	
	var contactsFilter: String {
		get {
			let raw = config.getString(section: "ui", key: "contacts_filter", defaultString: "")
			return safeString(raw, defaultValue: "")
		}
		set {
			config.setString(section: "ui", key: "contacts_filter", value: newValue)
		}
	}
	
	var lastManuallyDialedNumber: String {
		get {
			let raw = config.getString(section: "ui", key: "last_manually_dialed_number", defaultString: "")
			return safeString(raw, defaultValue: "")
		}
		set {
			config.setString(section: "ui", key: "last_manually_dialed_number", value: newValue)
		}
	}

	var darkMode: Int {
		get {
			if !darkModeAllowed { return 0 }
			return config.getInt(section: "app", key: "dark_mode", defaultValue: -1)
		}
		set {
			config.setInt(section: "app", key: "dark_mode", value: newValue)
		}
	}
	
	var darkModeAllowed: Bool {
		get {
			config.getBool(section: "ui", key: "dark_mode_allowed", defaultValue: true)
		}
		set {
			config.setBool(section: "ui", key: "dark_mode_allowed", value: newValue)
		}
	}
	
	var defaultDomain: String {
		get { locked { _defaultDomain } }
		set { locked { _defaultDomain = newValue }; config.setString(section: "app", key: "default_domain", value: newValue) }
	}
	
	var defaultPass: String {
		get {
			config.getString(section: "app", key: "pass", defaultString: "")
		}
		set {
			config.setString(section: "app", key: "pass", value: newValue)
		}
	}
	
	var defaultUsername: String {
		get {
			config.getString(section: "app", key: "user", defaultString: "")
		}
		set {
			config.setString(section: "app", key: "user", value: newValue)
		}
	}
	
	var deviceName: String {
		get {
			let raw = config.getString(section: "app", key: "device", defaultString: "").trimmingCharacters(in: .whitespaces)
			return safeString(raw, defaultValue: "")
		}
		set {
			config.setString(section: "app", key: "device", value: newValue.trimmingCharacters(in: .whitespaces))
		}
	}
	
	var hideContactEdition: Bool {
		get { locked { _hideContactEdition } }
		set { locked { _hideContactEdition = newValue }; config.setBool(section: "ui", key: "hide_contact_edition", value: newValue) }
	}

	var disableAddContact: Bool {
		get { locked { _disableAddContact } }
		set { locked { _disableAddContact = newValue }; config.setBool(section: "ui", key: "disable_add_contact", value: newValue) }
	}

	var disableCallRecordings: Bool {
		get { locked { _disableCallRecordings } }
		set { locked { _disableCallRecordings = newValue }; config.setBool(section: "ui", key: "disable_call_recordings_feature", value: newValue) }
	}

	var disableChatFeature: Bool {
		get { locked { _disableChatFeature } }
		set { locked { _disableChatFeature = newValue }; config.setBool(section: "ui", key: "disable_chat_feature", value: newValue) }
	}
	
	var disableMeetings: Bool {
		get {
			config.getBool(section: "ui", key: "disable_meetings_feature", defaultValue: false)
		}
		set {
			config.setBool(section: "ui", key: "disable_meetings_feature", value: newValue)
		}
	}
	
	var earlymediaContentExtCatIdentifier: String {
		get {
			config.getString(section: "app", key: "extension_category", defaultString: "")
		}
		set {
			config.setString(section: "app", key: "extension_category", value: newValue)
		}
	}
	
	var enableSecureMode: Bool {
		get {
			config.getBool(section: "ui", key: "enable_secure_mode", defaultValue: true)
		}
		set {
			config.setBool(section: "ui", key: "enable_secure_mode", value: newValue)
		}
	}
	
	var firstLaunch: Bool {
		get {
			config.getBool(section: "app", key: "first_6.0_launch", defaultValue: true)
		}
		set {
			config.setBool(section: "app", key: "first_6.0_launch", value: newValue)
		}
	}
	
	var friendListInWhichStoreNewlyCreatedFriends: String {
		get { locked { _friendListInWhichStoreNewlyCreatedFriends } }
		set { locked { _friendListInWhichStoreNewlyCreatedFriends = newValue }; config.setString(section: "app", key: "friend_list_to_store_newly_created_contacts", value: newValue) }
	}
	
	var hideSettings: Bool {
		get {
			config.getBool(section: "ui", key: "hide_settings", defaultValue: false)
		}
		set {
			config.setBool(section: "ui", key: "hide_settings", value: newValue)
		}
	}
	
	var hideSipAddresses: Bool {
		get { locked { _suppressSipAddresses || _hideSipAddresses } }
		set { locked { _hideSipAddresses = newValue }; config.setBool(section: "ui", key: "hide_sip_addresses", value: newValue) }
	}

	/// Do not disturb (#22): incoming calls are declined with Busy and message notifications arrive
	/// without sound. Settable by provisioning ([app] do_not_disturb) and by the user in Settings.
	/// Read from the config on each access rather than cached: remote provisioning rewrites the
	/// config without calling reloadFromConfig(), so a cached copy could miss a provisioned value.
	var doNotDisturb: Bool {
		get {
			config.getBool(section: "app", key: "do_not_disturb", defaultValue: false)
		}
		set {
			config.setBool(section: "app", key: "do_not_disturb", value: newValue)
		}
	}

	var suppressSipAddresses: Bool {
		get { locked { _suppressSipAddresses } }
		set { locked { _suppressSipAddresses = newValue }; config.setBool(section: "ui", key: "suppress_sip_addresses", value: newValue) }
	}

	var onlyDisplaySipUriUsername: Bool {
		get {
			config.getBool(section: "ui", key: "only_display_sip_uri_username", defaultValue: true)
		}
		set {
			config.setBool(section: "ui", key: "only_display_sip_uri_username", value: newValue)
		}
	}

	/// Whether the device address book is read and merged into contacts (#23). Turn off, e.g. by
	/// provisioning, to only use contacts from the configuration (remote/CardDAV friend lists).
	/// Cached (like hideSipAddresses) because SwiftUI reads it from the main thread.
	var importNativeContacts: Bool {
		get { locked { _importNativeContacts } }
		set { locked { _importNativeContacts = newValue }; config.setBool(section: "app", key: "import_native_contacts", value: newValue) }
	}
	
	/// Set once the user picks "No" or "Import contacts" in onboarding or Settings (#23), so that
	/// their "No" is not mistaken for import_native_contacts=0 from provisioning, which hides the choice.
	var importNativeContactsChosenByUser: Bool {
		get { locked { _importNativeContactsChosenByUser } }
		set { locked { _importNativeContactsChosenByUser = newValue }; config.setBool(section: "app", key: "import_native_contacts_chosen_by_user", value: newValue) }
	}
	
	/// Whether to offer the "No / Import contacts" choice (#23): hidden only when import was
	/// turned off by provisioning rather than by the user.
	var showImportNativeContactsChoice: Bool {
		return locked { _importNativeContacts || _importNativeContactsChosenByUser }
	}
	
	/// Records the user's choice to import device contacts or not (#23).
	func chooseImportNativeContacts(_ value: Bool) {
		importNativeContacts = value
		importNativeContactsChosenByUser = true
	}

	/// Updates only the cached choice, for callers off the core queue; chooseImportNativeContacts
	/// must still follow on the core queue to write it to the config.
	func cacheImportNativeContactsChoice(_ value: Bool) {
		locked {
			_importNativeContacts = value
			_importNativeContactsChosenByUser = true
		}
	}

	var keepServiceAlive: Bool {
		get {
			config.getBool(section: "app", key: "keep_service_alive", defaultValue: false)
		}
		set {
			config.setBool(section: "app", key: "keep_service_alive", value: newValue)
		}
	}
	
	var linphoneConfigurationVersion: Int {
		get {
			config.getInt(section: "app", key: "config_version", defaultValue: 52005)
		}
		set {
			config.setInt(section: "app", key: "config_version", value: newValue)
		}
	}
	
	var markConversationAsReadWhenDismissingMessageNotification: Bool {
		get {
			config.getBool(section: "app", key: "mark_as_read_notif_dismissal", defaultValue: false)
		}
		set {
			config.setBool(section: "app", key: "mark_as_read_notif_dismissal", value: newValue)
		}
	}
	
	var maxAccountsCount: Int {
		get {
			config.getInt(section: "ui", key: "max_account", defaultValue: 0)
		}
		set {
			config.setInt(section: "ui", key: "max_account", value: newValue)
		}
	}
	
	var onlyAllowEarpieceDuringCall: Bool {
		get { locked { _onlyAllowEarpieceDuringCall } }
		set { locked { _onlyAllowEarpieceDuringCall = newValue }; config.setBool(section: "ui", key: "only_allow_earpiece_during_call", value: newValue) }
	}

	var printLogsInLogcat: Bool {
		get {
			config.getBool(section: "app", key: "debug", defaultValue: true)
		}
		set {
			config.setBool(section: "app", key: "debug", value: newValue)
		}
	}
	
	var publishPresence: Bool {
		get {
			config.getBool(section: "app", key: "publish_presence", defaultValue: true)
		}
		set {
			config.setBool(section: "app", key: "publish_presence", value: newValue)
		}
	}
	
	var pushNotificationsInterval: Int {
		get {
			config.getInt(section: "net", key: "pn-call-remote-push-interval", defaultValue: 3)
		}
		set {
			config.setInt(section: "net", key: "pn-call-remote-push-interval", value: newValue)
		}
	}
	
	var routeAudioToSpeakerWhenVideoIsEnabled: Bool {
		get {
			config.getBool(section: "app", key: "route_audio_to_speaker_when_video_enabled", defaultValue: true)
		}
		set {
			config.setBool(section: "app", key: "route_audio_to_speaker_when_video_enabled", value: newValue)
		}
	}
	
	var serveraddress: String {
		get {
			config.getString(section: "app", key: "server", defaultString: "")
		}
		set {
			config.setString(section: "app", key: "server", value: newValue)
		}
	}
	
	var showChatMessageContentInNotification: Bool {
		get {
			config.getBool(section: "ui", key: "display_notification_content", defaultValue: true)
		}
		set {
			config.setBool(section: "ui", key: "display_notification_content", value: newValue)
		}
	}
	
	var showDeveloperSettings: Bool {
		get { locked { _showDeveloperSettings } }
		set { locked { _showDeveloperSettings = newValue }; config.setBool(section: "ui", key: "show_developer_settings", value: newValue) }
	}
	
	var showDialogWhenCallingDeviceUuidDirectly: Bool {
		get {
			config.getBool(section: "app", key: "show_confirmation_dialog_zrtp_trust_call", defaultValue: true)
		}
		set {
			config.setBool(section: "app", key: "show_confirmation_dialog_zrtp_trust_call", value: newValue)
		}
	}
	
	var showFavoriteContacts: Bool {
		get {
			config.getBool(section: "ui", key: "show_favorites_contacts", defaultValue: true)
		}
		set {
			config.setBool(section: "ui", key: "show_favorites_contacts", value: newValue)
		}
	}
	
	var showMicSpeakerVuMeter: Bool {
		get {
			config.getBool(section: "ui", key: "show_mic_speaker_vu_meter", defaultValue: false)
		}
		set {
			config.setBool(section: "ui", key: "show_mic_speaker_vu_meter", value: newValue)
		}
	}
	
	var showPastMeetings: Bool {
		get {
			config.getBool(section: "ui", key: "show_past_meetings", defaultValue: true)
		}
		set {
			DispatchQueue.main.async {
				self.objectWillChange.send()
			}
			config.setBool(section: "ui", key: "show_past_meetings", value: newValue)
		}
	}
	
	var singleSignOnClientId: String {
		get {
			config.getString(section: "app", key: "oidc_client_id", defaultString: "linphone")
		}
		set {
			config.setString(section: "app", key: "oidc_client_id", value: newValue)
		}
	}
	
	var teamID: String {
		get {
			config.getString(section: "app", key: "team_id", defaultString: "")
		}
		set {
			config.setString(section: "app", key: "team_id", value: newValue)
		}
	}
	
	var themeAboutPictureUrl: String? {
		get { locked { _themeAboutPictureUrl } }
		set { locked { _themeAboutPictureUrl = newValue }; config.setString(section: "ui", key: "theme_about_picture_url", value: newValue) }
	}
	
	var themeMainColor: String {
		get {
			let raw = config.getString(section: "ui", key: "theme_main_color", defaultString: "orange")
			return safeString(raw, defaultValue: "orange")
		}
		set {
			config.setString(section: "ui", key: "theme_main_color", value: newValue)
		}
	}
	
	var vfsEnabled: Bool {
		get {
			config.getBool(section: "app", key: "vfs_enabled", defaultValue: false)
		}
		set {
			config.setBool(section: "app", key: "vfs_enabled", value: newValue)
		}
	}
	
	var voiceRecordingMaxDuration: Int {
		get {
			config.getInt(section: "app", key: "voice_recording_max_duration", defaultValue: 600000)
		}
		set {
			config.setInt(section: "app", key: "voice_recording_max_duration", value: newValue)
		}
	}
	
	private func copy(from: String, to: String, overrideIfExists: Bool = false) {
		let fileManager = FileManager.default
		if fileManager.fileExists(atPath: to), !overrideIfExists {
			return
		}
		
		if let assetPath = Bundle.main.path(forResource: from, ofType: "") {
			do {
				try fileManager.copyItem(atPath: assetPath, toPath: to)
			} catch {
				print("Error copying file: \(error)")
			}
		}
	}
	
	private func safeString(_ raw: String?, defaultValue: String = "") -> String {
		guard let raw = raw else { return defaultValue }
		if let data = raw.data(using: .utf8) {
			return String(decoding: data, as: UTF8.self)
		}
		return defaultValue
	}
}
