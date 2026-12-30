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
import SwiftUI

/// Shared bounds, defaults, and formatting for user-adjustable call audio gains (#38).
/// Kept consistent across iOS and Android (`AudioGainConfig.kt`).
enum AudioGainConfig {
	static let minGainDb: Float = -12
	static let maxGainDb: Float = 12
	static let defaultMicGainDb: Float = 6
	static let defaultSpeakerGainDb: Float = 0
	static let soundSection = "sound"
	static let micGainKey = "mic_gain_db"

	/// Seeds `defaultMicGainDb` once for existing installs whose user config has no
	/// `[sound] mic_gain_db` entry yet. Leaves any previously saved value untouched so user
	/// adjustments survive cold starts (#38).
	@discardableResult
	static func seedDefaultMicGainIfUnset(core: Core) -> Bool {
		guard let config = core.config else { return false }
		if config.hasEntry(section: soundSection, key: micGainKey) != 0 {
			return false
		}
		core.micGainDb = defaultMicGainDb
		return true
	}

	static func clampGainDb(_ raw: Float) -> Float {
		guard raw.isFinite else { return 0 }
		let rounded = raw.rounded()
		return min(max(rounded, minGainDb), maxGainDb)
	}

	static func formatGainDb(_ raw: Float) -> String {
		let db = Int(clampGainDb(raw))
		return db > 0 ? "+\(db) dB" : "\(db) dB"
	}
}

class SettingsViewModel: ObservableObject {
	
	static let TAG = "[SettingsViewModel]"
	
	private var coreDelegate: CoreDelegate?
	
	// Security settings
	@Published var enableVfs: Bool = false
	// @Published var preventScreenshots: Bool = false
	
	// Calls settings
	@Published var doNotDisturb: Bool = false
	// Main thread only
	private var doNotDisturbEdited = false
	@Published var adaptiveRateControl: Bool = false
	@Published var enableVideo: Bool = false
	@Published var autoRecord: Bool = false
	@Published var showVuMeters: Bool = false
	
	// Conversations settings
	@Published var autoDownload: Bool = false
	@Published var hideNotificationContent: Bool = false
	
	// Contacts settings
	@Published var importNativeContacts: Bool = true
	@Published var showImportNativeContacts: Bool = false
	@Published var ldapServers: [String] = []
	@Published var cardDavFriendsLists: [String] = []
	
	// Meetings settings
	@Published var defaultLayout: String = ""
	@Published var showPastMeetings: Bool = false
	
	// Network settings
	@Published var useWifiOnly: Bool = false
	// Tunnel (SIP and RTP over TLS 443, an-tunnel)
	@Published var isTunnelAvailable: Bool = false
	@Published var tunnelHost: String = ""
	@Published var tunnelPort: String = ""
	@Published var tunnelModeIndex: Int = 0 // 0 disabled, 1 always, 2 auto: same order as Tunnel.Mode
	private var tunnelInitial: (host: String, port: String, mode: Int) = ("", "", 0)
	// an-tunnel multipath ("Keep calls up with mobile data"): [tunnel] an_multipath
	@Published var tunnelMultipathIndex: Int = 0 // 0 off, 1 standby, 2 duplicate
	private var tunnelMultipathInitial: Int = 0
	static let tunnelMultipathValues = ["off", "standby", "duplicate"]
	@Published var allowIpv6: Bool = false
	
	// Advanced settings
	@Published var enableFec: Bool = false
	@Published var micGainDb: Double = Double(AudioGainConfig.defaultMicGainDb)
	@Published var playbackGainDb: Double = Double(AudioGainConfig.defaultSpeakerGainDb)
	@Published var mediaEncryption: String = ""
	@Published var mediaEncryptionMandatory: Bool = false
	@Published var acceptEarlyMedia: Bool = false
	@Published var allowOutgoingEarlyMedia: Bool = false
	@Published var deviceId: String = ""
	@Published var autoLogUploadAvailable: Bool = false
	@Published var autoLogUpload: Bool = true
	@Published var callAssist: Bool = false
	@Published var remoteProvisioningUrl: String = ""
	
	@Published var inputAudioDeviceLabels: [String] = []
	@Published var inputAudioDeviceValues: [AudioDevice] = []
	@Published var inputAudioDeviceIndex: Int = 0
	
	@Published var outputAudioDeviceLabels: [String] = []
	@Published var outputAudioDeviceValues: [AudioDevice] = []
	@Published var outputAudioDeviceIndex: Int = 0
	
	@Published var audioCodecs: [CodecModel] = []
	@Published var videoCodecs: [CodecModel] = []
	
	
	// Developer settings
	@Published var showDeveloperSettings: Bool = false
	@Published var printLogsInLogcat: Bool = false
	@Published var uploadServerUrl: String = ""
	@Published var logsUploadServerUrl: String = ""
	
	init() {
		CoreContext.shared.doOnCoreQueue { core in
			
			let enableVfsTmp = AppServices.corePreferences.vfsEnabled
			
			let doNotDisturbTmp = AppServices.corePreferences.doNotDisturb
			let adaptiveRateControlTmp = core.adaptiveRateControlEnabled
			let enableVideoTmp = core.videoEnabled
			let autoRecordTmp = AppServices.corePreferences.automaticallyStartCallRecording
			let showVuMetersTmp = AppServices.corePreferences.showMicSpeakerVuMeter
			
			let importNativeContactsTmp = AppServices.corePreferences.importNativeContacts
			let showImportNativeContactsTmp = AppServices.corePreferences.showImportNativeContactsChoice
			
			let autoDownloadTmp = core.maxSizeForAutoDownloadIncomingFiles == 0
			let hideNotificationContentTmp = !AppServices.corePreferences.showChatMessageContentInNotification
			
			let defaultLayoutTmp = core.defaultConferenceLayout.rawValue == 0 ? String(localized: "settings_meetings_layout_mosaic_label") : String(localized: "settings_meetings_layout_active_speaker_label")
			let showPastMeetingsTmp = AppServices.corePreferences.showPastMeetings
			
			let useWifiOnlyTmp = core.wifiOnlyEnabled
			let allowIpv6Tmp = core.ipv6Enabled
			let tunnelAvailableTmp = Core.tunnelAvailable()
			let tunnelServerTmp = core.tunnel?.servers.first
			let tunnelHostTmp = tunnelServerTmp?.host ?? ""
			let tunnelPortTmp = tunnelServerTmp.map { String($0.port) } ?? ""
			let tunnelModeTmp = Int(core.tunnel?.mode.rawValue ?? 0)
			let tunnelMultipathTmp: Int
			switch core.config?.getString(section: "tunnel", key: "an_multipath", defaultString: "off") ?? "off" {
			case "standby", "1": tunnelMultipathTmp = 1
			case "duplicate", "2": tunnelMultipathTmp = 2
			default: tunnelMultipathTmp = 0
			}
			
			// Advanced settings
			let enableFecTmp = core.fecEnabled
			let micGainDbTmp = Double(AudioGainConfig.clampGainDb(core.micGainDb))
			let playbackGainDbTmp = Double(AudioGainConfig.clampGainDb(core.playbackGainDb))
			var mediaEncryptionTmp = ""
			switch core.mediaEncryption {
			case .None:
				mediaEncryptionTmp = "None"
			case .SRTP:
				mediaEncryptionTmp = "SRTP"
			case .ZRTP:
				mediaEncryptionTmp = "ZRTP"
			case .DTLS:
				mediaEncryptionTmp = "DTLS"
			}
			let mediaEncryptionMandatoryTmp = core.isMediaEncryptionMandatory
			let acceptEarlyMediaTmp = AppServices.corePreferences.acceptEarlyMedia
			let allowOutgoingEarlyMediaTmp = AppServices.corePreferences.allowOutgoingEarlyMedia
			let deviceIdTmp = AppServices.corePreferences.deviceName
			// Only shown when provisioning turned automatic log upload on
			let autoLogUploadAvailableTmp = core.config?.getBool(section: "app", key: AutoLogUploader.enabledKey, defaultValue: false) ?? false
			let autoLogUploadTmp = !(core.config?.getBool(section: "app", key: AutoLogUploader.userDisabledKey, defaultValue: false) ?? false)
			let callAssistTmp = core.config?.getBool(section: CallAssistProtocol.configSection, key: CallAssistProtocol.configKey, defaultValue: false) ?? false
   			let remoteProvisioningUrlTmp = core.provisioningUri
			
			// Developer settings
			let showDeveloperSettingsTmp = AppServices.corePreferences.showDeveloperSettings
			let printLogsInLogcatTmp = AppServices.corePreferences.printLogsInLogcat
			let fileSharingServerUrlTmp = core.fileTransferServer
			let logsTransferServerTmp = core.logCollectionUploadServerUrl
			
			DispatchQueue.main.async {
				self.enableVfs = enableVfsTmp
				
				if !self.doNotDisturbEdited {
					self.doNotDisturb = doNotDisturbTmp
				}
				self.adaptiveRateControl = adaptiveRateControlTmp
				self.enableVideo = enableVideoTmp
				self.autoRecord = autoRecordTmp
				self.showVuMeters = showVuMetersTmp
				
				self.importNativeContacts = importNativeContactsTmp
				self.showImportNativeContacts = showImportNativeContactsTmp
				
				self.autoDownload = autoDownloadTmp
				self.hideNotificationContent = hideNotificationContentTmp
				
				self.defaultLayout = defaultLayoutTmp
				self.showPastMeetings = showPastMeetingsTmp
				
				self.useWifiOnly = useWifiOnlyTmp
				self.allowIpv6 = allowIpv6Tmp
				self.isTunnelAvailable = tunnelAvailableTmp
				self.tunnelHost = tunnelHostTmp
				self.tunnelPort = tunnelPortTmp
				self.tunnelModeIndex = tunnelModeTmp
				self.tunnelInitial = (tunnelHostTmp, tunnelPortTmp, tunnelModeTmp)
				self.tunnelMultipathIndex = tunnelMultipathTmp
				self.tunnelMultipathInitial = tunnelMultipathTmp
				
				// Advanced settings
				self.enableFec = enableFecTmp
				self.micGainDb = micGainDbTmp
				self.playbackGainDb = playbackGainDbTmp
				self.mediaEncryption = mediaEncryptionTmp
				self.mediaEncryptionMandatory = mediaEncryptionMandatoryTmp
				self.acceptEarlyMedia = acceptEarlyMediaTmp
				self.allowOutgoingEarlyMedia = allowOutgoingEarlyMediaTmp
				
				self.deviceId = deviceIdTmp
				self.autoLogUploadAvailable = autoLogUploadAvailableTmp
				self.autoLogUpload = autoLogUploadTmp
				self.callAssist = callAssistTmp
				self.remoteProvisioningUrl = remoteProvisioningUrlTmp ?? ""
				
				// Developer settings
				self.showDeveloperSettings = showDeveloperSettingsTmp
				self.printLogsInLogcat = printLogsInLogcatTmp
				self.uploadServerUrl = fileSharingServerUrlTmp ?? ""
				self.logsUploadServerUrl = logsTransferServerTmp ?? ""
				
				/*
				self.setupAudioDevices()
				
				self.coreDelegate = CoreDelegateStub(
					onAudioDevicesListUpdated: { (_: Core) in
						Log.info(
							"\(SettingsViewModel.TAG) Audio devices list has changed, update available input/output audio devices list"
						)
						self.setupAudioDevices()
					}
				)
				core.addDelegate(delegate: self.coreDelegate!)
				*/
				
				self.reloadLdapServers()
				self.reloadConfiguredCardDavServers()
				self.setupCodecs()
			}
		}
	}
	
	deinit {
		if let delegate = coreDelegate {
			CoreContext.shared.doOnCoreQueue { core in
				core.removeDelegate(delegate: delegate)
			}
		}
	}
	
	func reloadLdapServers() {
		CoreContext.shared.doOnCoreQueue { core in
			var list: [String] = []

			core.ldapList.forEach({ ldap in
				let label = ldap.params?.server ?? ""
				if !label.isEmpty {
					list.append(label)
				}
			})

			DispatchQueue.main.async {
				self.ldapServers = list
			}
		}
	}
	
	func reloadConfiguredCardDavServers() {
		CoreContext.shared.doOnCoreQueue { core in
			var list: [String] = []
			
			core.friendsLists.forEach({ friendList in
				if friendList.type == .CardDAV {
					let label = friendList.displayName ?? friendList.uri ?? ""
					if !label.isEmpty {
						list.append(label)
					}
				}
			})

			DispatchQueue.main.async {
				self.cardDavFriendsLists = list
				SharedMainViewModel.shared.updateCardDavFriendsListsCount(cardDavFriendsListsCount: self.cardDavFriendsLists.count)
			}
		}
	}

	
	func downloadAndApplyRemoteProvisioning() {
		Log.info("\(SettingsViewModel.TAG) Updating remote provisioning URI now and then download/apply it")
		
		let input = self.remoteProvisioningUrl
		CoreContext.shared.doOnCoreQueue { core in
			if input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
				if core.provisioningUri != nil {
					Log.info("\(SettingsViewModel.TAG) Clearing remote provisioning URI")
					CoreContext.shared.disableRemoteProvisioning(core: core)
				}
				return
			}

			guard let url = ProvisioningUrl.parse(input) else {
				Log.error("\(SettingsViewModel.TAG) Couldn't parse [\(input)] into a valid remote provisioning URL")
				DispatchQueue.main.async {
					ToastViewModel.shared.show("Failed_remote_provisioning_bad_uri")
				}
				return
			}

			if core.provisioningUri != url {
				// CoreContext displays the outcome
				CoreContext.shared.applyRemoteProvisioning(core: core, url: url)
			}
		}
	}
	
	func setInputAudioDevice(index: Int) {
		CoreContext.shared.doOnCoreQueue { core in
			let audioDevice = self.inputAudioDeviceValues[index]
			core.defaultInputAudioDevice = audioDevice
		}
	}
	
	func setOutputAudioDevice(index: Int) {
		CoreContext.shared.doOnCoreQueue { core in
			let audioDevice = self.outputAudioDeviceValues[index]
			core.defaultOutputAudioDevice = audioDevice
		}
	}
	
	func setupAudioDevices() {
		CoreContext.shared.doOnCoreQueue { core in
			DispatchQueue.main.async {
				self.inputAudioDeviceLabels = []
				self.inputAudioDeviceValues = []
				self.inputAudioDeviceIndex = 0
				self.outputAudioDeviceLabels = []
				self.outputAudioDeviceValues = []
				self.outputAudioDeviceIndex = 0
			}
			
			// let audioSession = AVAudioSession.sharedInstance()
			// try? audioSession.setActive(true)
			
			// Input Audio Devices
			var inputIndex = 0
			let defaultInputAudioDevice = core.defaultInputAudioDevice
			Log.info("\(SettingsViewModel.TAG) Current default input audio device is \(defaultInputAudioDevice?.id ?? "Error defaultInputAudioDevice id")")
			
			var inputAudioDeviceLabelsTmp = [String]()
			var inputAudioDeviceValuesTmp = [AudioDevice]()
			var inputAudioDeviceIndexTmp = inputIndex
			
			core.extendedAudioDevices.forEach { audioDevice in
				if audioDevice.hasCapability(capability: AudioDevice.Capabilities.CapabilityRecord) {
					inputAudioDeviceLabelsTmp.append(audioDevice.id)
					inputAudioDeviceValuesTmp.append(audioDevice)
					if audioDevice.id == defaultInputAudioDevice?.id {
						inputAudioDeviceIndexTmp = inputIndex
					}
					Log.info("\(SettingsViewModel.TAG) Input audio device is \(audioDevice.id) \(audioDevice.capabilities)")
					inputIndex += 1
				}
				Log.info("\(SettingsViewModel.TAG) ---- 1 Input audio device is \(audioDevice.id) \(audioDevice.capabilities)")
			}
			
			DispatchQueue.main.async {
				self.inputAudioDeviceLabels = inputAudioDeviceLabelsTmp
				self.inputAudioDeviceValues = inputAudioDeviceValuesTmp
				self.inputAudioDeviceIndex = inputAudioDeviceIndexTmp
			}
			
			// Output Audio Devices
			var outputIndex = 0
			let defaultOutputAudioDevice = core.defaultOutputAudioDevice
			Log.info("\(SettingsViewModel.TAG) Current default output audio device is \(defaultOutputAudioDevice?.id ?? "Error defaultOutputAudioDevice id")")
			
			var outputAudioDeviceLabelsTmp = [String]()
			var outputAudioDeviceValuesTmp = [AudioDevice]()
			var outputAudioDeviceIndexTmp = outputIndex
			
			core.extendedAudioDevices.forEach { audioDevice in
				if audioDevice.hasCapability(capability: AudioDevice.Capabilities.CapabilityPlay) {
					outputAudioDeviceLabelsTmp.append(audioDevice.id)
					outputAudioDeviceValuesTmp.append(audioDevice)
					if audioDevice.id == defaultOutputAudioDevice?.id {
						outputAudioDeviceIndexTmp = outputIndex
					}
					Log.info("\(SettingsViewModel.TAG) Output audio device is \(audioDevice.id) \(audioDevice.capabilities)")
					outputIndex += 1
				}
			}
			
			DispatchQueue.main.async {
				self.outputAudioDeviceLabels = outputAudioDeviceLabelsTmp
				self.outputAudioDeviceValues = outputAudioDeviceValuesTmp
				self.outputAudioDeviceIndex = outputAudioDeviceIndexTmp
			}
		}
	}
	
	func setupCodecs() {
		CoreContext.shared.doOnCoreQueue { core in
			var audioCodecsList: [CodecModel] = []
			for payload in core.audioPayloadTypes {
				let model = CodecModel(
					mimeType: payload.mimeType,
					clockRate: payload.clockRate,
					channels: payload.channels,
					recvFmtp: nil,
					isAudioCodec: true,
					enabled: payload.enabled(),
					onEnabledChanged: { enabled in
						payload.enable(enabled: enabled)
					}
				)
				audioCodecsList.append(model)
			}
			
			var videoCodecsList: [CodecModel] = []
			for payload in core.videoPayloadTypes {
				let model = CodecModel(
					mimeType: payload.mimeType,
					clockRate: -1,
					channels: -1,
					recvFmtp: payload.recvFmtp,
					isAudioCodec: false,
					enabled: payload.enabled(),
					onEnabledChanged: { enabled in
						payload.enable(enabled: enabled)
					}
				)
				videoCodecsList.append(model)
			}
			
			DispatchQueue.main.async {
				self.audioCodecs = audioCodecsList
				self.videoCodecs = videoCodecsList
			}
		}
	}
	
	func clearNativeFriendsDatabase() {
		CoreContext.shared.doOnCoreQueue { core in
			let nativeAddressBookFriendList = "Native address-book"
			if let list = core.getFriendListByName(name: nativeAddressBookFriendList) {
				let friends = list.friends
				Log.info("\(SettingsViewModel.TAG) Friend list to remove found with \(friends.count) friends")
				for friend in friends {
					_ = list.removeFriend(linphoneFriend: friend)
					ContactsManager.shared.invalidateFriendIndex()
				}
				core.removeFriendList(list: list)
				ContactsManager.shared.invalidateFriendIndex()
				Log.info("\(SettingsViewModel.TAG) Friend list \(nativeAddressBookFriendList) removed")
			}
			
			DispatchQueue.main.async {
				ToastViewModel.shared.show("Success_cleared_native_friends_toast")
			}
		}
	}
	
	func clearOrphanAuthInfo() {
		CoreContext.shared.doOnCoreQueue { core in
			var count = 0
			
			for authInfo in core.authInfoList {
				if let username = authInfo.username {
					let account = core.accountList.first {
						$0.params?.identityAddress?.username == username
					}
					
					if account == nil {
						Log.info("\(SettingsViewModel.TAG) Removing auth info \(authInfo) with username \(username) for which no account was found")
						core.removeAuthInfo(info: authInfo)
						count += 1
					}
				} else {
					Log.info("\(SettingsViewModel.TAG) Removing auth info \(authInfo) without username")
					core.removeAuthInfo(info: authInfo)
					count += 1
				}
			}
			
			if count == 0 {
				DispatchQueue.main.async {
					ToastViewModel.shared.show("Success_no_auth_info_removed_toast")
				}
			} else {
				DispatchQueue.main.async {
					ToastViewModel.shared.show("Success_cleared_auth_info_toast")
				}
			}
		}
	}
	
	func setDoNotDisturb(_ value: Bool) {
		doNotDisturbEdited = true
		doNotDisturb = value
		applyDoNotDisturb()
	}

	private func applyDoNotDisturb() {
		let doNotDisturb = self.doNotDisturb
		CoreContext.shared.doOnCoreQueue { core in
			if AppServices.corePreferences.doNotDisturb != doNotDisturb {
				AppServices.corePreferences.doNotDisturb = doNotDisturb
				// The notification service extension reads it from the shared config file
				do {
					try core.config?.sync()
				} catch {
					Log.error("\(SettingsViewModel.TAG) Unable to write config to disk: \(error)")
				}
				Log.info("\(SettingsViewModel.TAG) Do not disturb turned \(doNotDisturb ? "on" : "off")")
				SharedMainViewModel.shared.updateDoNotDisturb()
			}
		}
	}

	static let defaultTunnelMirrorPort = 20000 // our tunnel server's Auto mode probe port
	static let defaultTunnelMirrorDelayMs = 1000

	/// "Keep calls up with mobile data" is stored as soon as it is chosen: saving it only when
	/// Settings is left with the Back button lost the choice when Settings was left another way.
	func selectTunnelMultipath(_ index: Int) {
		self.tunnelMultipathIndex = index
		CoreContext.shared.doOnCoreQueue { core in
			self.saveTunnelMultipath(core: core, index: index)
		}
	}

	private func saveTunnelMultipath(core: Core, index: Int) {
		guard Core.tunnelAvailable(), index != self.tunnelMultipathInitial else { return }
		let value = SettingsViewModel.tunnelMultipathValues.indices.contains(index)
			? SettingsViewModel.tunnelMultipathValues[index] : "off"
		core.config?.setString(section: "tunnel", key: "an_multipath", value: value)
		try? core.config?.sync()
		self.tunnelMultipathInitial = index
		Log.info("\(SettingsViewModel.TAG) Tunnel an_multipath (keep calls up with mobile data) set to \(value)")
	}

	private func saveTunnelConfig(core: Core) {
		guard Core.tunnelAvailable(), let tunnel = core.tunnel else { return }
		self.saveTunnelMultipath(core: core, index: self.tunnelMultipathIndex)
		let host = self.tunnelHost.trimmingCharacters(in: .whitespacesAndNewlines)
		let port = self.tunnelPort.trimmingCharacters(in: .whitespacesAndNewlines)
		if (host, port, self.tunnelModeIndex) == self.tunnelInitial { return }

		// Keep the Auto mode probe settings that came from provisioning: they are not
		// shown here, and a new TunnelConfig would reset the mirror port to 12345,
		// where our server does not answer, so Auto would always use the tunnel.
		let previous = tunnel.servers.first
		if host != self.tunnelInitial.host || port != self.tunnelInitial.port {
			tunnel.cleanServers()
			if !host.isEmpty, let config = try? Factory.Instance.createTunnelConfig() {
				config.host = host
				config.port = Int(port) ?? 443
				config.remoteUdpMirrorPort = previous?.remoteUdpMirrorPort ?? SettingsViewModel.defaultTunnelMirrorPort
				config.delay = previous?.delay ?? SettingsViewModel.defaultTunnelMirrorDelayMs
				tunnel.addServer(tunnelConfig: config)
			}
		}
		if let mode = Tunnel.Mode(rawValue: self.tunnelModeIndex) {
			tunnel.mode = mode
		}
		self.tunnelInitial = (host, port, self.tunnelModeIndex)
		Log.info("\(SettingsViewModel.TAG) Tunnel set to mode \(self.tunnelModeIndex) via \(host):\(port)")
	}

	func saveChangesWhenLeaving() {
		CoreContext.shared.doOnCoreQueue { core in
			if AppServices.corePreferences.vfsEnabled != self.enableVfs {
				AppServices.corePreferences.vfsEnabled = self.enableVfs
			}

			if core.adaptiveRateControlEnabled != self.adaptiveRateControl {
				core.adaptiveRateControlEnabled = self.adaptiveRateControl
			}
			
			if core.videoEnabled != self.enableVideo {
				core.videoCaptureEnabled = self.enableVideo
				core.videoDisplayEnabled = self.enableVideo
			}
			
			if AppServices.corePreferences.automaticallyStartCallRecording != self.autoRecord {
				AppServices.corePreferences.automaticallyStartCallRecording = self.autoRecord
			}
			
			if AppServices.corePreferences.showMicSpeakerVuMeter != self.showVuMeters {
				AppServices.corePreferences.showMicSpeakerVuMeter = self.showVuMeters
			}
			
			if AppServices.corePreferences.importNativeContacts != self.importNativeContacts {
				AppServices.corePreferences.chooseImportNativeContacts(self.importNativeContacts)
				Log.info("\(SettingsViewModel.TAG) Import of device contacts turned \(self.importNativeContacts ? "on" : "off")")
				// Imports the device contacts, or clears the ones imported before (#23)
				ContactsManager.shared.fetchContacts()
			}
			
			if (core.maxSizeForAutoDownloadIncomingFiles == 0) != self.autoDownload {
				core.maxSizeForAutoDownloadIncomingFiles = self.autoDownload ? 0 : -1
			}
			
			if AppServices.corePreferences.showChatMessageContentInNotification == self.hideNotificationContent {
				AppServices.corePreferences.showChatMessageContentInNotification = !self.hideNotificationContent
			}
			
			if (core.defaultConferenceLayout.rawValue == 0) != (self.defaultLayout == String(localized: "settings_meetings_layout_mosaic_label")) {
				core.defaultConferenceLayout = self.defaultLayout == String(localized: "settings_meetings_layout_mosaic_label") ? .Grid : .ActiveSpeaker
			}
			
			if AppServices.corePreferences.showPastMeetings != self.showPastMeetings {
				AppServices.corePreferences.showPastMeetings = self.showPastMeetings
			}
			
			if core.wifiOnlyEnabled != self.useWifiOnly {
				core.wifiOnlyEnabled = self.useWifiOnly
			}

			self.saveTunnelConfig(core: core)
			
			if core.ipv6Enabled != self.allowIpv6 {
				core.ipv6Enabled = self.allowIpv6
			}
			
			if core.fecEnabled != self.enableFec {
				core.fecEnabled = self.enableFec
			}
			
			if (core.mediaEncryption == .None && self.mediaEncryption != "None")
				|| (core.mediaEncryption == .SRTP && self.mediaEncryption != "SRTP")
				|| (core.mediaEncryption == .ZRTP && self.mediaEncryption != "ZRTP")
				|| (core.mediaEncryption == .DTLS && self.mediaEncryption != "DTLS") {
				
				switch self.mediaEncryption {
				case "None":
					try? core.setMediaencryption(newValue: .None)
				case "SRTP":
					try? core.setMediaencryption(newValue: .SRTP)
				case "ZRTP":
					try? core.setMediaencryption(newValue: .ZRTP)
				case "DTLS":
					try? core.setMediaencryption(newValue: .DTLS)
				default:
					break
				}
			}
			
			if core.isMediaEncryptionMandatory != self.mediaEncryptionMandatory {
				core.mediaEncryptionMandatory = self.mediaEncryptionMandatory
			}
			
			if AppServices.corePreferences.acceptEarlyMedia != self.acceptEarlyMedia {
				AppServices.corePreferences.acceptEarlyMedia = self.acceptEarlyMedia
			}
			
			if AppServices.corePreferences.allowOutgoingEarlyMedia != self.allowOutgoingEarlyMedia {
				AppServices.corePreferences.allowOutgoingEarlyMedia = self.allowOutgoingEarlyMedia
			}
			
			if AppServices.corePreferences.deviceName != self.deviceId {
				AppServices.corePreferences.deviceName = self.deviceId
			}
			
			if self.autoLogUploadAvailable {
				core.config?.setBool(section: "app", key: AutoLogUploader.userDisabledKey, value: !self.autoLogUpload)
			}
			
			if core.config?.getBool(section: CallAssistProtocol.configSection, key: CallAssistProtocol.configKey, defaultValue: false) != self.callAssist {
				core.config?.setBool(section: CallAssistProtocol.configSection, key: CallAssistProtocol.configKey, value: self.callAssist)
			}
			
			// Developer settings
			if AppServices.corePreferences.showDeveloperSettings != self.showDeveloperSettings {
				AppServices.corePreferences.showDeveloperSettings = self.showDeveloperSettings
			}
			
			if AppServices.corePreferences.printLogsInLogcat != self.printLogsInLogcat {
				AppServices.corePreferences.printLogsInLogcat = self.printLogsInLogcat
			}
			
			if core.fileTransferServer != self.uploadServerUrl && !(core.fileTransferServer == nil && self.uploadServerUrl.isEmpty) {
				core.fileTransferServer = self.uploadServerUrl
			}
			
			if core.logCollectionUploadServerUrl != self.logsUploadServerUrl && !(core.logCollectionUploadServerUrl == nil && self.logsUploadServerUrl.isEmpty) {
				core.logCollectionUploadServerUrl = self.logsUploadServerUrl
			}
		}
	}

	func applyAudioGains() {
		let clampedMic = AudioGainConfig.clampGainDb(Float(micGainDb))
		let clampedSpeaker = AudioGainConfig.clampGainDb(Float(playbackGainDb))
		CoreContext.shared.doOnCoreQueue { core in
			if core.micGainDb != clampedMic {
				core.micGainDb = clampedMic
			}
			if core.playbackGainDb != clampedSpeaker {
				core.playbackGainDb = clampedSpeaker
			}
		}
	}

	func resetAudioGainsToDefaults() {
		let defaultMic = AudioGainConfig.defaultMicGainDb
		let defaultSpeaker = AudioGainConfig.defaultSpeakerGainDb
		micGainDb = Double(defaultMic)
		playbackGainDb = Double(defaultSpeaker)
		CoreContext.shared.doOnCoreQueue { core in
			core.micGainDb = defaultMic
			core.playbackGainDb = defaultSpeaker
			Log.info("[SettingsViewModel] Reset audio gains to defaults (mic=\(defaultMic) dB, speaker=\(defaultSpeaker) dB)")
		}
	}
}
