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
// swiftlint:disable cyclomatic_complexity
// swiftlint:disable identifier_name

import linphonesw
import Combine
import UniformTypeIdentifiers
import Network
import SwiftUI

#if USE_CRASHLYTICS
import Firebase
#endif

/// The defer-or-dispatch gate behind CoreContext.doOnCoreQueue, generic over its payload so it
/// can be unit tested without liblinphone (#52).
///
/// Closed (the default): submitted actions are kept, in order. Open: callers dispatch directly.
/// Opening hands back the backlog in the same lock acquisition that opens the gate, so an action
/// submitted concurrently either lands in that backlog or sees the gate open - it can't be
/// stranded (the drain race fixed in #50). The lock is never held while actions run, so an action
/// may submit more work.
final class DeferredDispatchGate<Payload> {
	typealias Action = (Payload) -> Void

	private let lock = NSLock()
	// Guarded by lock. nil means open; non-nil means closed, with the actions deferred so far.
	// The optional is the gate, so the gate and the backlog cannot disagree.
	private var pending: [Action]? = []

	/// Keeps `action` if the gate is closed and returns true. Returns false if it is open, in which
	/// case the caller must dispatch the action itself.
	func deferIfClosed(_ action: @escaping Action) -> Bool {
		lock.lock()
		defer { lock.unlock() }
		guard pending != nil else { return false }
		pending?.append(action)
		return true
	}

	/// Opens the gate and returns the backlog, oldest first, for the caller to run.
	func open() -> [Action] {
		lock.lock()
		defer { lock.unlock() }
		let backlog = pending ?? []
		pending = nil
		return backlog
	}

	/// Sends callers back to deferring. Idempotent, and never discards a backlog.
	func close() {
		lock.lock()
		defer { lock.unlock() }
		if pending == nil {
			pending = []
		}
	}

	var isOpen: Bool {
		lock.lock()
		defer { lock.unlock() }
		return pending == nil
	}
}

class CoreContext: ObservableObject {
	/// Drops the second copy of an inbound text with an X-Message-ID already seen (shared with the notification extension)
	static let inboundDedupe = InboundMessageDedupe(appGroupId: SharedMainViewModel.appGroupName)

    
    static let shared = CoreContext()

	/// Posted on the main queue once `shared` exists, so launches that never present a window
	/// (background or VoIP push launches) can still be handed the stashed push token (#42).
	static let didInstantiateNotification = Notification.Name("CoreContextDidInstantiate")
	private static let instantiationLock = NSLock()
	private static var instantiated = false
	/// True once `shared` has been created. Unlike touching `shared`, reading this never creates it.
	static var isInstantiated: Bool {
		instantiationLock.lock()
		defer { instantiationLock.unlock() }
		return instantiated
	}
    
	var pipViewModel = PIPViewModel()
	
	var coreVersion: String = Core.getVersion
	@Published var loggedIn: Bool = false
	@Published var loggingInProgress: Bool = false
	// registration bookkeeping for the presence refresh after a lost connection (core queue only)
	private var lastRegistrationStates: [String: RegistrationState] = [:]
	private var hadRegistration: Set<String> = []
	@Published var coreHasStartedOnce: Bool = false
	@Published var coreIsStarted: Bool = false // published for the view layer; doOnCoreQueue no longer gates on this
	@Published var codeScannerIsOpen: Bool = false
	@Published var assistantProvisioningInProgress: Bool = false

	/// Pure predicate shared by `RootView` and `HelpFragment` (#61): keeps the assistant
	/// mounted while a manually entered provisioning link restarts the Core (when `coreIsStarted`
	/// transiently drops to `false` with zero accounts).
	static func shouldShowAssistant(
		coreIsStarted: Bool,
		accountsEmpty: Bool,
		codeScannerIsOpen: Bool,
		assistantProvisioningInProgress: Bool,
		displayProfileMode: Bool
	) -> Bool {
		((codeScannerIsOpen || assistantProvisioningInProgress || coreIsStarted) && accountsEmpty)
			|| displayProfileMode
	}
	@Published var accounts: [AccountModel] = []
	@Published var shortcuts: [ShortcutModel] = []
	var mCore: Core!
	
	var bearerAuthInfoPendingPasswordUpdate: AuthInfo?
	var imdnToEverybodyThreshold: Bool = true
	/// How long incoming texts are held to be shown together (ms). It was 1000.
	static let chatAggregationDelayMs = 250
	static let oldChatAggregationDelayMs = 1000
	
	let monitor = NWPathMonitor()
	var networkStatusIsConnected: Bool = true // updated on core queue
	
	private var mCoreDelegate: CoreDelegate!
	
	private var phoneNoticesDelegate: CoreDelegate?
	// Open once the core has started and callers dispatch directly; closed (deferring) otherwise.
	private let dispatchGate = DeferredDispatchGate<Core>()
	/// Verifies registered `pn-prid` syntax after `.Ok` and performs bounded self-healing (#54). Must run on coreQueue.
	private let pushPridCoordinator = PushPridHealCoordinator()
	/// Bumped on every foreground entry (on coreQueue) so a deferred background stop can tell it is stale.
	private var foregroundGeneration = 0
	/// Times the core reached On; objects such as chat rooms belong to one start. Core queue only.
	private(set) var coreStartCount = 0
	private static let registerSettleAttempts = 20 // x 0.25 s
	private static let logUploadSettleAttempts = 100 // x 0.25 s, within the ~30 s background time
	private static let startSettleAttempts = 80 // x 0.25 s, within the ~30 s background time
	/// The longest the background stop keeps the core on for the unsubscribes' answers; it stops as soon as each has
	/// one. When the connection's DNS lifetime has passed, the SDK looks the proxy up again before it sends them, and
	/// gives an unanswered SRV query 3 s after the A answer. 5 s leaves time for the answers after that: on the
	/// simulator, 41 answers took 0.7 s to be handled once the lookup ended.
	static let unsubscribeWaitCapSeconds: TimeInterval = 5
	/// The same wait when the app is terminated, which leaves the app about 5 s in all, the core stop included
	static let terminationUnsubscribeWaitCapSeconds: TimeInterval = 3
	/// The unsubscribes started when the app went to the background; nil when there is nothing to wait for. Core queue.
	private var subscriptionDrain: SubscriptionDrain?
	/// The app's own message-summary subscription, held while the app is in the foreground only: the PBX no longer
	/// sends the count at each REGISTER. Core queue.
	private var voicemailEvent: Event?
	private var voicemailIdentity: String?
	private var voicemailEventDelegate: EventDelegate?
	/// Subscriptions just ended, kept referenced until the core stops so their unsubscribe is not dropped. Core queue.
	private var voicemailEnding: [Event] = []
	/// Set when the app becomes active (and by onEnterForeground), cleared by onEnterBackground; a push or background
	/// launch never sets it. Core queue.
	private var appInForeground = false
	/// Same as the presence Expires (SDK default 600 s). It must stay under the PBX's nonce lifetime on the app profile
	/// (900 s after the last request it authorized), so the unsubscribe at background is not challenged: the SDK drops
	/// a dialog whose Expires 0 is challenged, and the PBX then keeps the subscription until it expires.
	static let voicemailSubscribeExpires = 600
	/// Repeats while the core is On, see reassertMainCoreClaim. Core queue only.
	private var sharedCoreClaimTimer: DispatchSourceTimer?
	private var callStateCallBacks: [((Call.State) -> Void)] = []
	private var configuringStateCallBacks: [((ConfiguringState) -> Void)] = []
	
	var digestAuthInfoPendingPasswordUpdate: AuthInfo?
	
	@Published var reloadID = UUID()
	
	private init() {
		do {
			try initialiseCore()
		} catch {

		}
		observeMDMNotifications()
		observeAppActive()

		CoreContext.instantiationLock.lock()
		CoreContext.instantiated = true
		CoreContext.instantiationLock.unlock()
		// Async: observers read `shared`, which must not be touched while it is still being initialised
		DispatchQueue.main.async {
			NotificationCenter.default.post(name: CoreContext.didInstantiateNotification, object: nil)
		}
	}

	// MARK: - MDM notifications

	private func observeMDMNotifications() {
		NotificationCenter.default.addObserver(self, selector: #selector(onMDMConfigurationApplied(_:)), name: MDMManager.configurationAppliedNotification, object: nil)
		NotificationCenter.default.addObserver(self, selector: #selector(onMDMConfigurationRemoved), name: MDMManager.configurationRemovedNotification, object: nil)
	}

	@objc private func onMDMConfigurationApplied(_ notification: Notification) {
		Log.info("[CoreContext] MDM configuration applied, refreshing configuration")
		CoreContext.shared.doOnCoreQueue { core in
			self.handleConfigurationChanged(status: .Successful)
		}
	}

	@objc private func onMDMConfigurationRemoved() {
		doOnCoreQueue { core in
			Log.info("[CoreContext] MDM configuration removed, re-initializing app to default state")
			var startCore = false
			if core.globalState == .On {
				core.stop()
				startCore = true
			}
			AppServices.resetConfig()
			if startCore {
				CoreContext.clearOwedPhoneNotices()
				try?core.start()
			}
			self.handleConfigurationChanged(status: .Successful)
		}
	}

	/// Shared handler for configuration changes (both from core provisioning and MDM).
	private func handleConfigurationChanged(status: ConfiguringState) {
		if status == .Successful {
			AppServices.corePreferences.reloadFromConfig()
		}
		let themeMainColor = AppServices.corePreferences.themeMainColor
		SharedMainViewModel.shared.updateConfigChanges()
		if status == .Successful {
			var accountModels: [AccountModel] = []
			for account in self.mCore.accountList {
				accountModels.append(AccountModel(account: account, core: self.mCore))
			}
			DispatchQueue.main.async {
					self.accounts = accountModels
					if accountModels.isEmpty {
						self.loggingInProgress = false
						self.loggedIn = false
					}
					ThemeManager.shared.applyTheme(named: themeMainColor)
					self.reloadID = UUID()
			}
		}
	}
	
	/// Runs `lambda` on the core queue. If the caller is already on that queue it runs inline,
	/// regardless of `synchronous`; otherwise `synchronous` picks `sync` over `async`.
	/// Skipped with a warning if the core is Off, or handed to `ifOff` instead when one is given.
	func doOnCoreQueueCoreStarted(synchronous: Bool = false, ifOff: (() -> Void)? = nil, lambda: @escaping (Core) -> Void) {
		let isOnQueue = DispatchQueue.getSpecific(key: coreQueueKey) != nil

		let execute = {
			guard self.mCore.globalState != .Off else {
				if let ifOff {
					ifOff()
				} else {
					Log.warn("Skipped execution: core is off")
				}
				return
			}
			lambda(self.mCore)
		}
		
		switch (synchronous, isOnQueue) {
		case (true, true), (false, true):
			// Already on the queue → run directly
			execute()
		case (true, false):
			coreQueue.sync(execute: execute)
		case (false, false):
			coreQueue.async(execute: execute)
		}
	}
	
	private let coreQueueKey: DispatchSpecificKey<Void> = {
		let key = DispatchSpecificKey<Void>()
		coreQueue.setSpecific(key: key, value: ())
		return key
	}()
	
	func initialiseCore() throws {
		Log.info("Initialising core")
#if USE_CRASHLYTICS
		FirebaseApp.configure()
		Log.installCrashBreadcrumbFlush()
#endif
		monitor.pathUpdateHandler = { path in
			let isConnected = path.status == .satisfied
			if self.networkStatusIsConnected != isConnected {
				DispatchQueue.main.async {
					if isConnected {
						Log.info("Network is now satisfied")
						ToastViewModel.shared.show("Success_toast_network_connected")
					} else {
						Log.error("Network is now \(path.status)")
						ToastViewModel.shared.show("Unavailable_network")
					}
				}
				self.networkStatusIsConnected = isConnected
			}
			
		}
		monitor.start(queue: coreQueue)
		
		coreQueue.async {
			LoggingService.Instance.logLevel = LogLevel.Debug
			Factory.Instance.logCollectionPath = Factory.Instance.getDataDir(context: UnsafeMutablePointer<Int8>(mutating: (SharedMainViewModel.appGroupName as NSString).utf8String))
			Factory.Instance.enableLogCollection(state: LogCollectionState.Enabled)

			MDMManager.shared.loadXMLConfigFromMdm(config: AppServices.config)

			self.mCore = try? Factory.Instance.createSharedCoreWithConfig(config: AppServices.config, systemContext: Unmanaged.passUnretained(coreQueue).toOpaque(), appGroupId: SharedMainViewModel.appGroupName, mainCore: true)

			MDMManager.shared.applyMdmConfigToCore(core: self.mCore)
			self.startObservingMDMConfigurationUpdates()

			// Contacts without any SIP address or phone number must still be
			// returned by the magic search so they show up in the contacts list.
			self.mCore.config?.setBool(section: "magic_search", key: "return_empty_friends", value: true)
			
			// Every incoming text waited a full second before it showed, in the app and in the notification extension
			// (same settings): the batching only needs to cover texts arriving back to back
			if let config = self.mCore.config,
			   config.getInt(section: "sip", key: "chat_messages_aggregation_delay", defaultValue: 0) == CoreContext.oldChatAggregationDelayMs {
				config.setInt(section: "sip", key: "chat_messages_aggregation_delay", value: CoreContext.chatAggregationDelayMs)
			}
			
			
			self.mCore.callkitEnabled = true
			self.mCore.pushNotificationEnabled = true
			
			let appGitVersion = AppGitInfo.commit
			let appGitBranch = AppGitInfo.branch
			let appGitTag = AppGitInfo.tag
			let sdkGitVersion = linphonesw.LinphoneSdkInfos.version
			var sdkGitBranch = linphonesw.LinphoneSdkInfos.branch
			
			if sdkGitBranch.hasPrefix("remotes/origin/") {
				sdkGitBranch = String(sdkGitBranch.dropFirst("remotes/origin/".count))
			}
			
			Log.info("Git Info — App: \(AppGitInfo.marketingVersion) (\(AppGitInfo.build)) \(appGitTag + "-" + appGitVersion) [\(appGitBranch)] | SDK: \(sdkGitVersion) [\(sdkGitBranch)]")
			
			let userAgent = "Accelerate NetworksiOS/\(AppGitInfo.identifier) (\(UIDevice.current.localizedModel.replacingOccurrences(of: "'", with: ""))) LinphoneSDK"
			self.mCore.setUserAgent(name: userAgent, version: self.coreVersion)
			
			self.mCore.videoPreviewEnabled = false
			self.mCore.fecEnabled = true
			
			let filesDirectoriesURL = FileUtil.sharedContainerUrl().appendingPathComponent("Library/Images")
			self.mCore.chatMessageFilesDirectories = [filesDirectoriesURL.path]
			
			//self.copyDatabaseFileToDocumentsDirectory()
			
			let shortcutsCount = self.mCore.config!.getInt(section: "ui", key: "shortcut_count", defaultValue: 0)
			if shortcutsCount > 0 {
				var shortcuts: [ShortcutModel] = []
				for i in 0...shortcutsCount {
					let shortcutSection = "shortcut_\(i)"
					let link = self.mCore.config!.getString(section: shortcutSection, key: "link", defaultString: "")
					let linkUrl = URL(string: link)
					let name = self.mCore.config!.getString(section: shortcutSection, key: "name", defaultString: "")
					let iconLink = self.mCore.config!.getString(section: shortcutSection, key: "icon", defaultString: "")
					let iconLinkUrl =  URL(string: iconLink)
					
					if linkUrl == nil {
						Log.error("Could not add shortcut #\(i) pointing to \(name) because the link URL '\(link)' is invalid")
						continue
					}
					if iconLinkUrl == nil {
						Log.error("Could not add shortcut #\(i) pointing to \(name) because the icon link URL '\(iconLink)' is invalid")
						continue
					}
					shortcuts.append(ShortcutModel(linkUrl: linkUrl!, name: name, iconLinkUrl: iconLinkUrl!))
				}
				
				DispatchQueue.main.async {
					self.shortcuts = shortcuts
				}
			}
			
			for acc in self.mCore.accountList {
				self.forceRemotePushToMatchVoipPushSettings(account: acc)
			}
			
			let fm = FileManager.default
			
			let folderURL = FileUtil.sharedContainerUrl().appendingPathComponent("Library/Images")
			if !fm.fileExists(atPath: folderURL.path) {
				do {
					try fm.createDirectory(
						at: folderURL,
						withIntermediateDirectories: true,
						attributes: nil
					)
					print("Images directory created.")
				} catch {
					print("Error creating directory: \(error)")
				}
			} else {
				print("Images directory already exists.")
			}
			
			let container = FileUtil.sharedContainerUrl()
			let recordingsDir = container.appendingPathComponent("Library/Recordings")
			
			if !fm.fileExists(atPath: recordingsDir.path) {
				do {
					try fm.createDirectory(
						at: recordingsDir,
						withIntermediateDirectories: true,
						attributes: nil
					)
					print("Recordings directory created.")
				} catch {
					print("Error creating directory: \(error)")
				}
			} else {
				print("Recordings directory already exists.")
			}
			
			self.mCoreDelegate = CoreDelegateStub(onGlobalStateChanged: { (core: Core, state: GlobalState, _: String) in
				if state == GlobalState.Startup {
					// The provisioned directory is checked off the core queue once the Core is On and synced only when
					// it changed (ContactsManager.syncDirectoryIfChanged): the SDK's own download at every start parsed
					// every vCard on the core queue. Startup comes before the SDK reads this flag.
					core.config?.setBool(section: "misc", key: "fetch_contacts_vcard_list_at_startup", value: false)
					CoreContext.forgetSharedInstanceId(core: core)
					CoreContext.renewInstanceIdAfterRestore(core: core, vendorId: UIDevice.current.identifierForVendor?.uuidString)
					CoreContext.announceInstanceToProvisioning(core: core)
					ContactsManager.shared.takeOverPresenceSwitch(core: core)
					// A new start has no subscription left from the last one: its first registration is not a
					// "registered again" that would start every presence subscription over a second time
					self.hadRegistration.removeAll()
				}
				if state == GlobalState.On {
					if let dbPath = ConversationAliasMerger.defaultDatabasePath(appGroupId: SharedMainViewModel.appGroupName) {
						// Core has opened the merged DB and loaded chat rooms; delete the short-lived backup.
						_ = core.chatRooms
						ConversationAliasMerger.cleanupBackup(dbPath: dbPath)
					}
#if DEBUG
					let pushEnvironment = ".dev"
#else
					let pushEnvironment = ""
#endif

					if MagicSearchSingleton.shared.magicSearch == nil {
						MagicSearchSingleton.shared.recreateMagicSearch(core: core)
					}

					for authInfo in core.authInfoList {
						guard let authDomain = authInfo.domain, !authDomain.isEmpty else { continue }
						guard authDomain.contains(":") || authDomain.contains(";") else { continue }
						if let parsedDomain = try? Factory.Instance.createAddress(addr: "sip:user@" + authDomain),
						   let host = parsedDomain.domain, !host.isEmpty, host != authDomain {
							Log.info("[CoreContext] Auth info [\(authInfo.username ?? "")]: normalizing domain [\(authDomain)] into [\(host)]")
							authInfo.domain = host
						}
					}

					for account in core.accountList {
						let newParams = account.params?.clone()
						if account.params?.pushNotificationConfig?.provider != ("apns" + pushEnvironment) {
							Log.info("Account \(String(describing: newParams?.identityAddress?.asStringUriOnly())) - updating apple push provider from \(String(describing: newParams?.pushNotificationConfig?.provider)) to apns\(pushEnvironment)")
							newParams?.pushNotificationConfig?.provider = "apns" + pushEnvironment
						}

						if account.params?.internationalPrefix == nil {
							Log.info("Account \(account.displayName()): no international prefix set, adding 1 US by default: \(account.params?.internationalPrefix ?? "NIL")")
							newParams?.internationalPrefix = "1"
							newParams?.internationalPrefixIsoCountryCode = "US"
							newParams?.useInternationalPrefixForCallsAndChats = true
						} else if account.params?.internationalPrefixIsoCountryCode == "USA" {
							newParams?.internationalPrefixIsoCountryCode = "US"
						}
						account.params = newParams
					}
					
					coreQueue.async {
						self.pushPridCoordinator.beginCoreStartCycle()
						self.startDispatch()
					}
					
					var accountModels: [AccountModel] = []
					for account in self.mCore.accountList {
						accountModels.append(AccountModel(account: account, core: self.mCore))
					}
					
					self.dropForeignRlsUri(core: core)
					self.coreStartCount += 1
					self.startSharedCoreClaimGuard()
					// remote provisioning (Configuring) may have set the SDK's presence switch again
					ContactsManager.shared.takeOverPresenceSwitch(core: core)
					ContactsManager.shared.applyPresenceSubscriptions(core: core, reason: "core started")
					self.registerAgainAfterProvisioning(core: core)
					coreQueue.async {
						self.applyPendingProvisioning(core: core, reason: "core started")
					}
					MessageSendWatchdog.shared.attach(core: core)
					self.runMigration()
					// Also the daily catch-up (background refresh tasks are not guaranteed to run), held for a while
					// after the start, which may be a push's
					AutoLogUploader.shared.onCoreStarted(core: core)
					VoicemailService.shared.updateConfigured(core: core)
					RingPriorityService.shared.updateConfigured(core: core)
					// Every foreground start (and the start after provisioning): fill history gaps from the PBX
					HistorySync.shared.onCoreStarted(core: core)
					ContactsManager.shared.syncDirectoryIfChanged(core: core)
					self.showCachedVoicemailCount(core: core)
					self.updateVoicemailSubscription(core: core, reason: "core started")
					
					DispatchQueue.main.async {
						self.coreHasStartedOnce = true
						self.coreIsStarted = true
						self.accounts = accountModels
					}
				} else {
					if state == GlobalState.Shutdown {
						// a stop that did not go through the background drain (provisioning restart): the SDK's own
						// shutdown still sends this unsubscribe
						self.endVoicemailSubscription(reason: "core stopping")
					} else if state == GlobalState.Off {
						self.voicemailEvent = nil
						self.voicemailIdentity = nil
						self.voicemailEnding = []
					}
					self.stopDispatch()
					MagicSearchSingleton.shared.destroyMagicSearch()
					DispatchQueue.main.async {
						self.coreIsStarted = state == GlobalState.On
					}
				}
				
			}, onPushNotificationReceived: { (_: Core, _: String) in
				// The INVITE follows its push by a few seconds: no automatic log upload meanwhile
				AutoLogUploader.shared.onPushReceived()
			}, onCallStateChanged: { (core: Core, call: Call, cstate: Call.State, message: String) in
				TelecomManager.shared.onCallStateChanged(core: core, call: call, state: cstate, message: message)

				if cstate == .OutgoingInit || cstate == .IncomingReceived || cstate == .PushIncomingReceived {
					// an-tunnel multipath: what this call starts with (the SDK applies [tunnel] an_multipath now;
					// the tunnel library pins the second path to pdp_ip0, the cellular interface)
					let multipath = core.config?.getString(section: "tunnel", key: "an_multipath", defaultString: "off") ?? "off"
					Log.info("[Tunnel Multipath] call: [tunnel] an_multipath=[\(multipath)], tunnel in use [\(core.tunnel?.activated ?? false)]")
				}

				if cstate == .Released && core.calls.isEmpty {
					// A mute must not carry over into the next call
					if !core.micEnabled {
						core.micEnabled = true
					}
					AutoLogUploader.shared.onLastCallReleased(core: core)
					// out of this callback: applying it restarts the Core
					coreQueue.async {
						self.applyPendingProvisioning(core: core, reason: "last call ended")
					}
				}
				
				if core.calls.isEmpty {
					DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
						if UIApplication.shared.applicationState == .background {
							Log.info("[CoreContext] core is currently in background with no calls, triggering onEnterBackground procedure")
							self.onEnterBackground()
						}
					}
				}
			}, onAuthenticationRequested: { (core: Core, authInfo: AuthInfo, method: AuthMethod) in
                guard self.networkStatusIsConnected else {
                    Log.warn("[CoreContext] Authentication requested while device is offline, ignoring")
                    return
                }
                
				if method == .Bearer {
					if let server = authInfo.authorizationServer, !server.isEmpty {
						Log.info("Authentication requested method is Bearer, starting Single Sign On activity with server URL \(server) and username \(authInfo.username ?? "")")
						self.bearerAuthInfoPendingPasswordUpdate = authInfo
						SingleSignOnManager.shared.setUp(ssoUrl: server, user: authInfo.username ?? "")
					}
				}
				
				if method == .HttpDigest {
					guard let username = authInfo.username, let domain = authInfo.domain, let realm = authInfo.realm else {
						Log.error("Authentication requested but either username [\(String(describing: authInfo.username))], domain [\(String(describing: authInfo.domain))] or server [\(String(describing: authInfo.authorizationServer))] is nil or empty!")
						return
					}
					
					guard let accountFound = core.accountList.first(where: {
						$0.params?.identityAddress?.username == authInfo.username &&
						$0.params?.identityAddress?.domain == authInfo.domain
					}) else {
						Log.info("[CoreContext] Failed to find account matching auth info, aborting auth dialog")
						return
					}

					let identity = "\(authInfo.username ?? "username")@\(authInfo.domain ?? "domain")"
					Log.info("[CoreContext] Authentication requested method is HttpDigest, showing dialog asking user for password for identity [\(identity)]")
					
					DispatchQueue.main.async {
						NotificationCenter.default.post(
							name: NSNotification.Name("PasswordUpdate"),
							object: nil,
							userInfo: ["address": "sip:" + identity]
						)
					}
					
					self.digestAuthInfoPendingPasswordUpdate = authInfo
				}
			}, onTransferStateChanged: { (_: Core, transferred: Call, callState: Call.State) in
				Log.info("[CoreContext] Transferred call \(transferred.remoteAddress!.asStringUriOnly()) state changed \(callState)")
				DispatchQueue.main.async {
					if callState == Call.State.Connected {
						ToastViewModel.shared.show("Success_toast_call_transfer_successful")
					} else if callState == Call.State.OutgoingProgress {
						ToastViewModel.shared.show("Success_toast_call_transfer_in_progress")
					} else if callState == Call.State.End || callState == Call.State.Error {
						ToastViewModel.shared.show("Failed_toast_call_transfer_failed")
					}
				}
			}, onConfiguringStatus: { (core: Core, status: ConfiguringState, message: String) in
				Log.info("New configuration state is \(status) = \(message)\n")
				if self.isProvisioningRollbackPending(core: core) {
					switch status {
					case .Failed:
						// Read before the rollback replaces it, the failure toast depends on it
						let failedUri = core.provisioningUri
						// Passing nil disables remote provisioning, an empty string would throw
						let rollbackUri = self.provisioningRollbackUri(core: core)
						let previous = rollbackUri.isEmpty ? nil : rollbackUri
						Log.warn("[CoreContext] Remote provisioning from [\(failedUri ?? "")] failed with [\(message)], restoring [\(previous ?? "nil")]")
						try? core.setProvisioninguri(newValue: previous)
						// Compare as URIs, not raw strings: the Core may store the previous one normalized, and a
						// cosmetic difference must never remove the accounts. Only act when the failed URI stayed.
						let kept = core.provisioningUri
						if !CoreContext.sameProvisioningUri(kept, previous) && CoreContext.sameProvisioningUri(kept, failedUri) {
							// liblinphone refused the previous URI (unparseable), so the failed one is still in
							// misc/config-uri and would be retried on every launch with no rollback left
							// (android #45). Disable provisioning and remove the accounts it configured so the
							// assistant shows; call logs and conversations are kept.
							Log.error("[CoreContext] Failed to restore previous provisioning URI [\(previous ?? "nil")], core kept [\(core.provisioningUri ?? "nil")]; disabling remote provisioning and removing accounts")
							try? core.setProvisioninguri(newValue: nil)
							self.removeAccountsKeepingHistory(core: core)
						}
						self.clearProvisioningRollback(core: core)
						let toast = ProvisioningUrl.failureToast(for: message, uri: failedUri)
						DispatchQueue.main.async {
							ToastViewModel.shared.show(toast)
						}
					case .Successful:
						// The served payload sets misc/config-uri itself, nothing to restore
						self.clearProvisioningRollback(core: core)
						VoicemailService.shared.updateConfigured(core: core)
						RingPriorityService.shared.updateConfigured(core: core)
						DispatchQueue.main.async {
							ToastViewModel.shared.show("Success_uri_handler_config_success")
						}
					case .Skipped:
						// Skipped is also what liblinphone reports when the Core stops with a fetch in flight
						// (app killed, Core restarted), so the URI is still unconfirmed: keep the rollback
						// and let the outcome of its next fetch decide, unless there's nothing left to fetch
						if (core.provisioningUri ?? "").isEmpty {
							Log.info("[CoreContext] Remote provisioning is disabled, dropping pending rollback")
							self.clearProvisioningRollback(core: core)
						}
					}
				}
				self.handleConfigurationChanged(status: status)
			}, onLogCollectionUploadStateChanged: { (core: Core, state: Core.LogCollectionUploadState, info: String) in
				// Automatic uploads must not touch the clipboard or show the Help screen's toast
				if AutoLogUploader.shared.onUploadStateChanged(core: core, state: state, info: info) {
					return
				}
				if state == .NotDelivered {
					DispatchQueue.main.async {
						ToastViewModel.shared.show("Failed_send_logs")
					}
				}
				if state == .Delivered, let link = URL(string: info), link.scheme?.lowercased() == "https", link.host != nil {
					DispatchQueue.main.async {
						UIPasteboard.general.setValue(info, forPasteboardType: UTType.plainText.identifier)
						ToastViewModel.shared.show("Success_send_logs")
						// as Android and the 5.x builds do: open a mail to our feedback address with the log link
						let subject = "\(Bundle.main.displayName) iOS logs"
						var mail = URLComponents()
						mail.scheme = "mailto"
						mail.path = "feedback@acceleratenetworks.com"
						mail.queryItems = [URLQueryItem(name: "subject", value: subject), URLQueryItem(name: "body", value: info)]
						if let url = mail.url {
							UIApplication.shared.open(url)
						}
					}
				}
			}, onAccountRegistrationStateChanged: { (core: Core, account: Account, state: RegistrationState, message: String) in
				// If account has been configured correctly, we will go through Progress and Ok states
				// Otherwise, we will be Failed.
				Log.info("New registration state is \(state) for user id " +
						 "\( String(describing: account.params?.identityAddress?.asString())) = \(message)\n")
				
				let accountKey = account.params?.identityAddress?.asStringUriOnly() ?? ""
				let previousState = self.lastRegistrationStates[accountKey]
				self.lastRegistrationStates[accountKey] = state

				switch state {
				case .Ok:
					DispatchQueue.main.async {
						NotificationCenter.default.post(name: NSNotification.Name("CoreStarted"), object: nil)
					}
					ContactsManager.shared.fetchContacts()
					self.leaveMovedConferenceRooms(core: core)

					// Registered again after the connection was lost (proxy restart, network change): the server may still
					// send presence on the old subscriptions, which the SDK refuses, so busy lamps would stay stale.
					// Start the presence subscriptions over.
					if self.hadRegistration.contains(accountKey) && (previousState == .Failed || previousState == .Progress) {
						ContactsManager.shared.restartPresenceSubscriptions(core: core, reason: "Registered again after a lost connection")
					}
					let reconnected = self.hadRegistration.contains(accountKey) && (previousState == .Failed || previousState == .Progress)
					self.hadRegistration.insert(accountKey)
					if account.getCobject == core.defaultAccount?.getCobject {
						self.updateVoicemailSubscription(core: core, reason: "registered", reconnected: reconnected)
					}
					
					if let defaultAccountParams = self.mCore.defaultAccount?.params, defaultAccountParams.publishEnabled == false {
						let params = defaultAccountParams
						let clonedParams = params.clone()
						clonedParams?.publishEnabled = true
						self.mCore.defaultAccount?.params = clonedParams
					}
					
					if self.mCore.consolidatedPresence !=  ConsolidatedPresence.Online {
						self.updatePresence(core: self.mCore, presence: ConsolidatedPresence.Online)
					}

					self.verifyRegisteredPushPrid(core: core, account: account)
				case .Cleared:
					Log.info("[CoreContext][onAccountRegistrationStateChanged] Account \(account.displayName()) registration was cleared.")
				case .Failed:
					Log.error("[CoreContext][onAccountRegistrationStateChanged] Account \(account.displayName()) registration failed.")
				default:
					break
				}
				
				TelecomManager.shared.onAccountRegistrationStateChanged(core: core, account: account, state: state, message: message)
				
				DispatchQueue.main.async {
					if state == .Ok {
						self.loggingInProgress = false
						self.loggedIn = true
					} else if state == .Progress || state == .Refreshing {
						self.loggingInProgress = true
					} else if state == .Cleared {
						self.loggingInProgress = false
						self.loggedIn = false
					} else if state == .Failed {
						self.loggingInProgress = false
						self.loggedIn = false

					}
				}
			}, onDefaultAccountChanged: { (_: Core, account: Account?) in
				if let account = account, self.mCore.globalState == GlobalState.On {
					Log.info("[CoreContext][onDefaultAccountChanged] Default account set to: \(account.displayName())")
					DispatchQueue.main.async {
						for accountModel in self.accounts {
							accountModel.isDefaultAccount = accountModel.account == account
						}
						
						NotificationCenter.default.post(name: NSNotification.Name("DefaultAccountChanged"), object: nil)
					}
					
					ContactsManager.shared.fetchContacts()
					self.updateVoicemailSubscription(core: self.mCore, reason: "default account changed")
				}
			}, onAccountAdded: { (_: Core, acc: Account) in
				self.forceRemotePushToMatchVoipPushSettings(account: acc)
				
				var accountModels: [AccountModel] = []
				for account in self.mCore.accountList {
					accountModels.append(AccountModel(account: account, core: self.mCore))
				}
				DispatchQueue.main.async {
					self.accounts = accountModels
				}
			}, onAccountRemoved: { (_: Core, acc: Account) in
				var accountModels: [AccountModel] = []
				for account in self.mCore.accountList {
					accountModels.append(AccountModel(account: account, core: self.mCore))
				}
				DispatchQueue.main.async {
					self.accounts = accountModels
				}
			}, onMessageWaitingIndicationChanged: { (core: Core, _: Event, mwi: MessageWaitingIndication) in
				self.handleMessageWaitingIndication(core: core, mwi: mwi, fromOurSubscription: false)
			})
			
			// Before every other app delegate (the SDK calls them in the order they were added): a second copy of a text
			// the PBX sent twice is out of the database before they count it or show it
			if let inboundDedupe = CoreContext.inboundDedupe {
				self.mCore.addDelegate(delegate: inboundDedupe.makeCoreDelegate())
			}
			self.mCore.addDelegate(delegate: self.mCoreDelegate)

			// No delivered notice to a phone number, nor for a group text from one: the SDK decides right after these
			// callbacks
			PhoneReadNotices.recover(core: self.mCore)
			PhoneReadNotices.onNextCoreTurn = { block in coreQueue.async(execute: block) }
			let phoneNotices = CoreDelegateStub(onMessageReceived: { (core: Core, room: ChatRoom, message: ChatMessage) in
				PhoneReadNotices.beforeDeliveredNotice(core: core, room: room, messages: [message])
				PhoneReadNotices.watchDownload(core: core, room: room, message: message)
				coreQueue.async { PhoneReadNotices.afterDeliveredNotices(core: core) }
			}, onMessagesReceived: { (core: Core, room: ChatRoom, messages: [ChatMessage]) in
				PhoneReadNotices.beforeDeliveredNotice(core: core, room: room, messages: messages)
				messages.forEach { PhoneReadNotices.watchDownload(core: core, room: room, message: $0) }
				coreQueue.async { PhoneReadNotices.afterDeliveredNotices(core: core) }
			})
			self.phoneNoticesDelegate = phoneNotices
			self.mCore.addDelegate(delegate: phoneNotices)
			
			self.mCore.autoIterateEnabled = true

			if let dbPath = ConversationAliasMerger.defaultDatabasePath(appGroupId: SharedMainViewModel.appGroupName) {
				let scheme = self.mCore.config?.getString(section: "app", key: "chat_peer_scheme", defaultString: "sip") ?? "sip"
				do {
					let result = try ConversationAliasMerger.runForIOS(dbPath: dbPath, preferredScheme: scheme)
					if result.mergedRooms > 0 || result.renamedRooms > 0 {
						Log.info("[CoreContext] ConversationAliasMerger merged=\(result.mergedRooms) renamed=\(result.renamedRooms) deduped=\(result.dedupedMessages)")
					} else if result.skipped {
						Log.info("[CoreContext] ConversationAliasMerger skipped (\(result.skipReason ?? ""))")
					}
				} catch {
					Log.error("[CoreContext] ConversationAliasMerger failed (rolled back cleanly): \(error)")
				}
				self.repairGroupServerRooms(dbPath: dbPath, scheme: scheme)
			}

			CoreContext.clearStaleMainCoreState(appGroup: SharedMainViewModel.appGroupName)
			CoreContext.clearOwedPhoneNotices()
			try? self.mCore.start()
		}
	}

	/// A main app process that ended with its Core still running (closed from the app switcher, stopped by the
	/// system or a crash) leaves the shared-core state "main core started" behind. At the next launch the SDK took it
	/// for another running core and waited 3 s on the core queue for it to stop before starting. Only one main app
	/// process can run, so at the first start of this process that state is always stale. Core queue, before start.
	/// Core queue. Every 2 s while the core is On: refreshes the shared-core time, so the notification extension can
	/// tell a running app from one that was killed or crashed with its core On (SharedCoreClaim.staleAfterMs), and
	/// checks that the shared-core state still says the app's core runs.
	private func startSharedCoreClaimGuard() {
		sharedCoreClaimTimer?.cancel()
		let timer = DispatchSource.makeTimerSource(queue: coreQueue)
		let period = SharedCoreClaim.heartbeatSeconds
		timer.schedule(deadline: .now() + .seconds(period), repeating: .seconds(period), leeway: .milliseconds(500))
		timer.setEventHandler { [weak self] in
			guard let self else { return }
			guard self.mCore.globalState == .On else {
				self.sharedCoreClaimTimer?.cancel()
				self.sharedCoreClaimTimer = nil
				return
			}
			if !self.reassertMainCoreClaim(core: self.mCore, reason: "check"),
			   let defaults = UserDefaults(suiteName: SharedMainViewModel.appGroupName) {
				defaults.set(SharedCoreClaim.clockMs(), forKey: SharedCoreClaim.lastUpdateKey)
			}
		}
		sharedCoreClaimTimer = timer
		timer.resume()
	}

	/// The SDK's shared-core state (UserDefaults ACTIVE_SHARED_CORE in the app group) tells the notification extension
	/// whether the app's core runs: 1 = yes, it then gets the message from the app. Anything else while the app's core
	/// is On (reset after the app was suspended with its core On, or an extension core ran meanwhile) makes every
	/// chat push start a second registering core with the same instance, which takes over the registrar binding and
	/// leaves the app on a connection the server no longer uses. Restores the state and registers again on a fresh
	/// connection. Core queue only. Returns true when the state had been lost.
	@discardableResult
	func reassertMainCoreClaim(core: Core, reason: String) -> Bool {
		guard core.globalState == .On, let defaults = UserDefaults(suiteName: SharedMainViewModel.appGroupName) else { return false }
		// shared-core-helpers.h: 0 noCoreStarted, 1 mainCoreStarted, 2 executorCoreStarted, 3 executorCoreStopped,
		// 4 executorCoreStopping
		let state = defaults.integer(forKey: CoreContext.sharedCoreStateKey)
		guard state != 1 else { return false }
		if state == 2 {
			// The SDK's own request to an extension core to stop (IosSharedCoreHelpers::stopSharedCores)
			CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
												 CFNotificationName(CoreContext.sharedCoreStateKey as CFString), nil, nil, true)
		}
		defaults.set(1, forKey: CoreContext.sharedCoreStateKey)
		defaults.set(CoreContext.sharedCoreClockMs(), forKey: "LAST_UPDATE_TIME_SHARED_CORE")
		if core.calls.isEmpty {
			Log.warn("[CoreContext] Shared-core state was \(state) with the app's core On (\(reason)): restored, registering again on a new connection")
			// Closes the connections and registers again at once: the old one may be dead after a suspension
			core.networkReachable = false
			core.networkReachable = true
		} else {
			Log.warn("[CoreContext] Shared-core state was \(state) with the app's core On (\(reason)): restored, refreshing registration (call in progress)")
			core.refreshRegisters()
		}
		return true
	}

	static let sharedCoreStateKey = "ACTIVE_SHARED_CORE"

	/// The SDK's clock for LAST_UPDATE_TIME_SHARED_CORE (bctbx_get_cur_time_ms: CLOCK_MONOTONIC, in ms)
	static func sharedCoreClockMs() -> Int {
		var ts = timespec()
		clock_gettime(CLOCK_MONOTONIC, &ts)
		return Int(ts.tv_sec) * 1000 + (Int(ts.tv_nsec) + 500_000) / 1_000_000
	}

	/// Every core start sends the delivered notices the database still owes, whatever the conversation: texts from
	/// phone numbers owe none (PhoneReadNotices). Group texts from app users that the notification extension left
	/// owed go out here, through the app's own rooms. Before each start.
	static func clearOwedPhoneNotices() {
		guard let dbPath = PhoneReadNotices.databasePath(appGroupId: SharedMainViewModel.appGroupName) else { return }
		let cleared = PhoneReadNotices.clearOwed(dbPath: dbPath)
		if cleared > 0 {
			Log.info("[CoreContext] Cleared \(cleared) delivered/read notice(s) owed to phone numbers")
		}
	}

	private static func clearStaleMainCoreState(appGroup: String) {
		// SDK shared-core states (shared-core-helpers.h): 0 noCoreStarted, 1 mainCoreStarted
		let key = "ACTIVE_SHARED_CORE"
		guard let defaults = UserDefaults(suiteName: appGroup), defaults.integer(forKey: key) == 1 else { return }
		defaults.set(0, forKey: key)
		Log.info("[CoreContext] Cleared the shared-core state left by the previous run (its Core was not stopped)")
	}
	
	func updatePresence(core: Core, presence: ConsolidatedPresence) {
		if core.config!.getBool(section: "app", key: "publish_presence", defaultValue: true) {
			core.consolidatedPresence = presence
		}
	}
	
	/// Sets `url` as the provisioning URI and restarts the Core to fetch it.
	/// misc/config-uri is written before the fetch, so the previous value is
	/// restored if the attempt fails, otherwise a bad URL is retried on every start.
	/// Must run on the core queue, and not from inside a Core callback, as it stops the Core.
	/// During a call nothing is restarted: the link is saved and applied once the last call ends
	/// (applyPendingProvisioning), and false is returned.
	@discardableResult
	func applyRemoteProvisioning(core: Core, url: String) -> Bool {
		if !core.calls.isEmpty {
			// restarting the Core would end the call
			core.config?.setString(section: "app", key: CoreContext.pendingProvisioningUriKey, value: url)
			syncConfig(core: core)
			Log.info("[CoreContext] \(core.calls.count) call(s) in progress: the provisioning link is saved and applied when the last one ends")
			DispatchQueue.main.async {
				ToastViewModel.shared.show("Info_remote_provisioning_after_call")
			}
			return false
		}
		let previous = core.provisioningUri
		// Armed before the URI is written so that it's never on disk without its rollback.
		// If an attempt is already pending, keep the URI from before it, the pending one isn't confirmed
		let armed = !isProvisioningRollbackPending(core: core)
		if armed {
			core.config?.setBool(section: "app", key: CoreContext.provisioningRollbackPendingKey, value: true)
			core.config?.setString(section: "app", key: CoreContext.provisioningRollbackUriKey, value: previous ?? "")
		}

		do {
			try core.setProvisioninguri(newValue: url)
		} catch {
			// Nothing was written, and restarting would re-provision from the previous URI
			Log.error("[CoreContext] Unable to set remote provisioning URI [\(url)], keeping [\(previous ?? "nil")]: \(error)")
			if armed {
				clearProvisioningRollback(core: core)
			}
			DispatchQueue.main.async {
				ToastViewModel.shared.show("Failed_remote_provisioning_bad_uri")
			}
			return false
		}

		// Accounts allowed to use push are not unregistered when the Core stops (that would drop their push binding),
		// so a payload for another identity left the old one bound on the server, which kept forking calls and texts
		// to a device that no longer has it, for days. Unregister them first; the ones the payload keeps register
		// again once the Core is back on (registerAgainAfterProvisioning).
		let registered = core.accountList.filter { $0.params?.registerEnabled == true && $0.state == .Ok }
		if !registered.isEmpty {
			let identities = registered.compactMap { $0.params?.identityAddress?.asStringUriOnly() }
			core.config?.setString(section: "app", key: CoreContext.provisioningUnregisteredKey, value: identities.joined(separator: "\n"))
			let known = core.accountList.compactMap { $0.params?.identityAddress?.asStringUriOnly() }
			core.config?.setString(section: "app", key: CoreContext.provisioningKnownKey, value: known.joined(separator: "\n"))
		}
		// Flush now, the app may well be killed while the fetch is in flight
		syncConfig(core: core)
		Log.info("[CoreContext] Remote provisioning URI set to [\(url)] (rollback is [\(provisioningRollbackUri(core: core))]), restarting Core")
		if registered.isEmpty {
			return restartCoreForProvisioning(core: core)
		}
		for account in registered {
			Log.info("[CoreContext] Unregistering [\(account.params?.identityAddress?.asStringUriOnly() ?? "nil")] before remote provisioning")
			if let params = account.params?.clone() {
				params.registerEnabled = false
				account.params = params
			}
		}
		waitForUnregisterThenRestart(core: core, accounts: registered, deadline: Date().addingTimeInterval(CoreContext.provisioningUnregisterWait))
		return true
	}

	/// [app] key: a provisioning link received during a call, applied when the last call ends
	private static let pendingProvisioningUriKey = "provisioning_pending_after_call"

	/// Applies the provisioning link saved during a call, once no call is left (the last call released, or the next
	/// Core start if the app was killed first). Core queue, never from inside a Core callback (it restarts the Core).
	func applyPendingProvisioning(core: Core, reason: String) {
		guard core.calls.isEmpty,
			  let url = core.config?.getString(section: "app", key: CoreContext.pendingProvisioningUriKey, defaultString: ""),
			  !url.isEmpty else { return }
		core.config?.setString(section: "app", key: CoreContext.pendingProvisioningUriKey, value: "")
		Log.info("[CoreContext] No call left (\(reason)): applying the provisioning link saved during the call")
		applyRemoteProvisioning(core: core, url: url)
	}

	private static let provisioningUnregisterWait: TimeInterval = 5
	/// Identities unregistered before a provisioning restart, to register again if the payload keeps them
	private static let provisioningUnregisteredKey = "provisioning_unregistered"
	/// Every identity there before that provisioning restart: one not in it is new, and registers too
	private static let provisioningKnownKey = "provisioning_known"

	/// Core queue: polls until the accounts are unregistered (Expires 0 answered), at most until `deadline`.
	private func waitForUnregisterThenRestart(core: Core, accounts: [Account], deadline: Date) {
		let pending = accounts.filter { $0.state == .Ok || $0.state == .Progress || $0.state == .Refreshing }
		if !pending.isEmpty && Date() < deadline {
			coreQueue.asyncAfter(deadline: .now() + 0.1) {
				self.waitForUnregisterThenRestart(core: core, accounts: accounts, deadline: deadline)
			}
			return
		}
		if pending.isEmpty {
			Log.info("[CoreContext] Accounts unregistered, restarting the Core")
		} else {
			Log.warn("[CoreContext] \(pending.count) account(s) still not unregistered, restarting the Core anyway")
		}
		restartCoreForProvisioning(core: core)
	}

	@discardableResult
	private func restartCoreForProvisioning(core: Core) -> Bool {
		core.stop()
		do {
			CoreContext.clearOwedPhoneNotices()
			try core.start()
			return true
		} catch {
			Log.error("[CoreContext] Unable to restart Core after setting remote provisioning URI: \(error)")
			return false
		}
	}

	/// After a provisioning restart (Core On): the accounts unregistered for it that the payload kept register again,
	/// and so do new identities, which inherit the disabled registration when the payload reuses the account's
	/// section without setting it. Core queue.
	private func registerAgainAfterProvisioning(core: Core) {
		let saved = core.config?.getString(section: "app", key: CoreContext.provisioningUnregisteredKey, defaultString: "") ?? ""
		guard !saved.isEmpty else { return }
		let wanted = Set(saved.split(separator: "\n").map(String.init))
		let knownSaved = core.config?.getString(section: "app", key: CoreContext.provisioningKnownKey, defaultString: "") ?? ""
		let known = Set(knownSaved.split(separator: "\n").map(String.init))
		core.config?.setString(section: "app", key: CoreContext.provisioningUnregisteredKey, value: "")
		core.config?.setString(section: "app", key: CoreContext.provisioningKnownKey, value: "")
		for account in core.accountList {
			guard let identity = account.params?.identityAddress?.asStringUriOnly(),
				  wanted.contains(identity) || !known.contains(identity),
				  account.params?.registerEnabled == false, let params = account.params?.clone() else { continue }
			Log.info("[CoreContext] [\(identity)] is \(wanted.contains(identity) ? "still there" : "new") after remote provisioning, registering it")
			params.registerEnabled = true
			account.params = params
		}
		syncConfig(core: core)
	}

	/// Removes every account and its auth info, but not the call logs and conversations that
	/// removeAccountWithData would delete (android #45). Must run on the core queue.
	private func removeAccountsKeepingHistory(core: Core) {
		for account in core.accountList {
			Log.warn("[CoreContext] Removing account [\(account.params?.identityAddress?.asStringUriOnly() ?? "nil")], keeping its history")
			if let authInfo = account.findAuthInfo() {
				core.removeAuthInfo(info: authInfo)
			}
			core.removeAccount(account: account)
		}
	}

	/// Turns remote provisioning off without restarting the Core. Must run on the core queue.
	func disableRemoteProvisioning(core: Core) {
		Log.info("[CoreContext] Disabling remote provisioning")
		do {
			// Passing nil disables remote provisioning, an empty string would throw
			try core.setProvisioninguri(newValue: nil)
		} catch {
			Log.error("[CoreContext] Unable to disable remote provisioning: \(error)")
		}
		// Nothing will be fetched anymore, so nothing to roll back to. This also flushes the
		// cleared URI to disk, as no Core restart follows to do it
		clearProvisioningRollback(core: core)
	}

	// The rollback lives in the Core's config rather than in memory, so it survives the app being killed
	// mid-fetch: the next launch fetches the unconfirmed URI again, and that outcome resolves it.
	// Accessed through core.config rather than AppServices.corePreferences, which wraps a different
	// Config instance after an MDM reset.
	private static let provisioningRollbackPendingKey = "provisioning_rollback_pending"
	private static let provisioningRollbackUriKey = "provisioning_rollback_uri"

	/// True when two provisioning URIs name the same thing (nil and empty are the same; scheme and host ignore case).
	static func sameProvisioningUri(_ a: String?, _ b: String?) -> Bool {
		let x = (a ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
		let y = (b ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
		if x == y { return true }
		if x.isEmpty || y.isEmpty { return false }
		guard let u = URLComponents(string: x), let v = URLComponents(string: y) else { return false }
		func path(_ c: URLComponents) -> String { c.percentEncodedPath.isEmpty ? "/" : c.percentEncodedPath }
		return u.scheme?.lowercased() == v.scheme?.lowercased()
			&& u.host?.lowercased() == v.host?.lowercased()
			&& u.port == v.port
			&& path(u) == path(v)
			&& (u.percentEncodedQuery ?? "") == (v.percentEncodedQuery ?? "")
	}

	private func isProvisioningRollbackPending(core: Core) -> Bool {
		return core.config?.getBool(section: "app", key: CoreContext.provisioningRollbackPendingKey, defaultValue: false) ?? false
	}

	/// Provisioning URI to restore if the pending one fails, empty if there was none.
	private func provisioningRollbackUri(core: Core) -> String {
		return core.config?.getString(section: "app", key: CoreContext.provisioningRollbackUriKey, defaultString: "") ?? ""
	}

	private func clearProvisioningRollback(core: Core) {
		core.config?.setBool(section: "app", key: CoreContext.provisioningRollbackPendingKey, value: false)
		core.config?.setString(section: "app", key: CoreContext.provisioningRollbackUriKey, value: "")
		syncConfig(core: core)
	}

	private func syncConfig(core: Core) {
		do {
			try core.config?.sync()
		} catch {
			Log.error("[CoreContext] Unable to write config to disk: \(error)")
		}
	}

	/// linphonerc-default carries the linphone.org list server ([sip] rls_uri), and old installs keep it in each
	/// friend list's own RLS address (friends DB, which provisioning never touches): with it every friend list, the PBX
	/// directory included, is watched with one list SUBSCRIBE to that server, which our proxy refuses to relay, so no
	/// presence ever shows. Linphone.org list server and conference factory URIs are dropped from the config, every
	/// list and every account unless an account is on linphone.org (see UpstreamServiceUris), and each watched friend
	/// gets its own SUBSCRIBE (as the Android app does). Every start: provisioning may bring it back. Core queue.
	func dropForeignRlsUri(core: Core) {
		let accountDomains = core.accountList.map { $0.params?.identityAddress?.domain }
		func drop(_ domain: String?) -> Bool { UpstreamServiceUris.shouldDrop(domain, accountDomains: accountDomains) }

		let rlsUri = core.config?.getString(section: "sip", key: "rls_uri", defaultString: "") ?? ""
		if drop(UpstreamServiceUris.sipUriDomain(rlsUri)) {
			Log.warn("[CoreContext] Removing upstream rls_uri [\(rlsUri)] from [sip] section")
			core.config?.setString(section: "sip", key: "rls_uri", value: "")
		}
		for friendList in core.friendsLists {
			guard let rls = friendList.rlsAddress, drop(rls.domain) else { continue }
			Log.warn("[CoreContext] Removing upstream RLS URI [\(rls.asStringUriOnly())] from friend list [\(friendList.displayName ?? "")]")
			friendList.rlsAddress = nil
		}
		for account in core.accountList {
			guard let params = account.params else { continue }
			let dropChat = params.conferenceFactoryAddress.map { drop($0.domain) } ?? false
			let dropMeetings = params.audioVideoConferenceFactoryAddress.map { drop($0.domain) } ?? false
			if !dropChat && !dropMeetings { continue }
			Log.warn("[CoreContext] Removing upstream conference factories from account [\(params.identityAddress?.asStringUriOnly() ?? "")]: chat [\(dropChat)] meetings [\(dropMeetings)]")
			guard let clone = params.clone() else { continue }
			if dropChat { clone.conferenceFactoryAddress = nil }
			if dropMeetings { clone.audioVideoConferenceFactoryAddress = nil }
			account.params = clone
		}
	}

	func onEnterForeground() {
		coreQueue.async {
			Log.info("[onEnterForegroundOrBackground] Entering foreground")
			self.foregroundGeneration += 1
			self.appInForeground = true

			let wasOn = self.mCore.globalState == .On
			if !wasOn { CoreContext.clearOwedPhoneNotices() }
			let endingPresence = ContactsManager.shared.presenceEndingActive
			self.finishSubscriptionDrain(reason: "back in the foreground")
			try? self.mCore.start()
			if wasOn {
				// The core was not stopped in the background: the notification extension may have registered in its
				// place meanwhile
				self.reassertMainCoreClaim(core: self.mCore, reason: "foreground")
				// back before the core stopped: the subscriptions ended for the stop are started again
				if endingPresence {
					ContactsManager.shared.applyPresenceSubscriptions(core: self.mCore, reason: "back in the foreground")
				}
				self.updateVoicemailSubscription(core: self.mCore, reason: "back in the foreground")
			}
			AppServices.corePreferences.reloadFromConfig()
			ContactsManager.shared.refreshPbxStatus(core: self.mCore)
		}
	}

	func onEnterBackground() {
		// Keep running long enough to let an in-flight REGISTER settle before the core is stopped (#53)
		var backgroundTask = UIBackgroundTaskIdentifier.invalid
		backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "CoreContext.stopCore") {
			UIApplication.shared.endBackgroundTask(backgroundTask)
			backgroundTask = .invalid
		}
		let endBackgroundTask = {
			DispatchQueue.main.async {
				if backgroundTask != .invalid {
					UIApplication.shared.endBackgroundTask(backgroundTask)
					backgroundTask = .invalid
				}
			}
		}

		coreQueue.async {
			if AutoLogUploader.shared.isEnabled(core: self.mCore) {
				AutoLogUploader.scheduleBackgroundRefresh()
			}
			Log.info("[onEnterForegroundOrBackground] Entering background, un-PUBLISHING presence info")
			self.appInForeground = false
			
			self.updatePresence(core: self.mCore, presence: .Offline)
			self.beginSubscriptionDrain(core: self.mCore)
			self.mCore.iterate()
			self.stopCoreWhenRegistrationsSettle(generation: self.foregroundGeneration, attempt: 0, completion: endBackgroundTask)
		}
	}

	/// Stopping the core tears down the transport, so a REGISTER still in flight is lost and the
	/// registrar keeps whatever binding it had (in the field, a malformed pn-prid for 3 h, #53).
	/// Wait, bounded, for no account to be in Progress. Must run on coreQueue.
	private func stopCoreWhenRegistrationsSettle(generation: Int, attempt: Int, polls: Int = 0, completion: @escaping () -> Void) {
		guard generation == foregroundGeneration else {
			// onEnterForeground has ended the drain and started the subscriptions again
			Log.info("[onEnterForegroundOrBackground] Back in foreground, dropping deferred core stop")
			completion()
			return
		}
		// calls, not currentCall: a call still in PushIncomingReceived is not current yet, and stopping the
		// core would end it after CallKit was told about it
		guard mCore.calls.isEmpty else {
			Log.info("[onEnterForegroundOrBackground] Skipped stop: active call in progress")
			restartSubscriptionsAfterSkippedStop()
			completion()
			return
		}
		guard mCore.globalState == .On else {
			// Still starting (remote provisioning can take seconds): wait for it rather than leave a core On in a
			// suspended app, which the notification extension then replaces at the registrar
			if (mCore.globalState == .Startup || mCore.globalState == .Configuring) && attempt < CoreContext.startSettleAttempts {
				if attempt == 0 {
					Log.info("[onEnterForegroundOrBackground] Delaying core stop, core is \(mCore.globalState)")
				}
				coreQueue.asyncAfter(deadline: .now() + 0.25) {
					self.stopCoreWhenRegistrationsSettle(generation: generation, attempt: attempt + 1, completion: completion)
				}
				return
			}
			Log.info("[onEnterForegroundOrBackground] Skipped stop: core is \(mCore.globalState)")
			finishSubscriptionDrain(reason: "stop skipped")
			completion()
			return
		}
		let registering = mCore.accountList.filter { $0.state == .Progress }
		let waitingRegistration = !registering.isEmpty && attempt < CoreContext.registerSettleAttempts
		// An automatic log upload after the last call also needs the core; it has its own timeout
		let uploadingLogs = AutoLogUploader.shared.isUploading && attempt < CoreContext.logUploadSettleAttempts
		// each SUBSCRIBE Expires: 0 was queued at once when the app went to the background; the core stays on until
		// every one has its answer, at most unsubscribeWaitCapSeconds
		let draining = subscriptionDrain?.shouldWait(now: Date()) ?? false
		if waitingRegistration || uploadingLogs || draining {
			if attempt == 0 && polls == 0 {
				Log.info("[onEnterForegroundOrBackground] Delaying core stop, \(registering.count) registration(s) in flight, log upload \(AutoLogUploader.shared.isUploading), ending subscriptions \(draining)")
			}
			// the unsubscribes alone are checked often: the answers usually take a round trip, not a quarter second
			let unsubscribesOnly = !waitingRegistration && !uploadingLogs
			coreQueue.asyncAfter(deadline: .now() + (unsubscribesOnly ? 0.05 : 0.25)) {
				self.stopCoreWhenRegistrationsSettle(generation: generation, attempt: unsubscribesOnly ? attempt : attempt + 1,
													 polls: polls + 1, completion: completion)
			}
			return
		}
		if !registering.isEmpty {
			Log.warn("[onEnterForegroundOrBackground] Registration still in flight after \(Double(attempt) * 0.25)s, stopping core anyway; it will re-register on next start")
		}
		guard mCore.calls.isEmpty else {
			Log.info("[onEnterForegroundOrBackground] Skipped stop: a call arrived while waiting")
			restartSubscriptionsAfterSkippedStop()
			completion()
			return
		}
		finishSubscriptionDrain(reason: "core stops")
		Log.info("[onEnterForegroundOrBackground] Stopping core because no active calls")
		mCore.stop()
		completion()
	}

	/// The app goes to the background and the core will stop: the subscriptions are ended first, while the core runs,
	/// and the stop waits (bounded) for them. Before, the core stopped 50 ms after the SDK queued the unsubscribes, so
	/// the PBX kept every dialog until it expired and sent NOTIFYs into the void. Not with a call: the core is not
	/// stopped then. Core queue.
	private func beginSubscriptionDrain(core: Core) {
		guard core.globalState == .On, core.calls.isEmpty else {
			updateVoicemailSubscription(core: core, reason: "background")
			return
		}
		// follows the SDK's lines from before the first unsubscribe is queued
		let drain = startSubscriptionDrain(cap: CoreContext.unsubscribeWaitCapSeconds)
		let voicemailEnded = updateVoicemailSubscription(core: core, reason: "background")
		let ending = ContactsManager.shared.endPresenceSubscriptions(core: core)
		if ending > 0 || voicemailEnded {
			subscriptionDrain = drain
		} else {
			Log.setLineObserver(nil)
			subscriptionDrain = nil
		}
	}

	/// Starts following the unsubscribes in the SDK's log, for the drain it returns. Core queue.
	private func startSubscriptionDrain(cap: TimeInterval) -> SubscriptionDrain {
		let tracker = UnsubscribeTracker()
		Log.setLineObserver { line in tracker.observe(line) }
		return SubscriptionDrain(started: Date(), seconds: cap, tracker: tracker)
	}

	/// Logs how the drain went and lets subscriptions start again. Core queue.
	private func finishSubscriptionDrain(reason: String) {
		let ended = ContactsManager.shared.presenceEndingDone()
		if let drain = subscriptionDrain {
			Log.setLineObserver(nil)
			let elapsed = Int(Date().timeIntervalSince(drain.started) * 1000)
			let counts = drain.tracker?.counts ?? UnsubscribeTracker.Counts()
			let outcome = counts.total == 0 && counts.listsClosed == 0
				? "none seen in the SDK log, waited the cap"
				: "\(counts.answered) answered, \(counts.sent) sent without an answer yet, \(counts.queued) never sent, \(counts.dropped) dropped unsent"
			Log.info("[onEnterForegroundOrBackground] \(ended) presence subscription(s) ended; unsubscribes: \(outcome); core kept on \(elapsed) ms for them (\(reason))")
		}
		subscriptionDrain = nil
	}

	/// The app is being terminated while its core runs: ends the subscriptions as the background stop does, iterating
	/// here until each unsubscribe has its answer, at most `limit` (termination gives a few seconds), then the caller
	/// stops the core. Core queue.
	func endSubscriptionsBeforeTermination(core: Core, limit: TimeInterval = CoreContext.terminationUnsubscribeWaitCapSeconds) {
		guard core.globalState == .On, core.calls.isEmpty else { return }
		appInForeground = false
		let drain = startSubscriptionDrain(cap: limit)
		let voicemailEnded = updateVoicemailSubscription(core: core, reason: "app terminated")
		guard ContactsManager.shared.endPresenceSubscriptions(core: core) > 0 || voicemailEnded else {
			Log.setLineObserver(nil)
			finishSubscriptionDrain(reason: "app terminated")
			return
		}
		subscriptionDrain = drain
		while drain.shouldWait(now: Date()) {
			core.iterate()
			usleep(20_000)
		}
		finishSubscriptionDrain(reason: "app terminated")
	}

	/// A call keeps the core on in the background: presence goes on as before. Core queue.
	private func restartSubscriptionsAfterSkippedStop() {
		let wasEnding = ContactsManager.shared.presenceEndingActive
		finishSubscriptionDrain(reason: "stop skipped")
		if wasEnding && mCore.globalState == .On {
			ContactsManager.shared.applyPresenceSubscriptions(core: mCore, reason: "core kept on for a call")
		}
	}

	/// The scenePhase handler only sees changes, not a cold launch's first one. A push or background launch stays in
	/// the background state until the user opens the app: leaving it is what starts the voicemail subscription.
	private func observeAppActive() {
		for name in [UIApplication.willEnterForegroundNotification, UIApplication.didBecomeActiveNotification] {
			NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
				self?.markAppActive(reason: "app in the foreground")
			}
		}
		// this context may be created after the app came to the foreground
		DispatchQueue.main.async { [weak self] in
			if UIApplication.shared.applicationState != .background {
				self?.markAppActive(reason: "launched in the foreground")
			}
		}
	}

	private func markAppActive(reason: String) {
		coreQueue.async {
			guard !self.appInForeground else { return }
			self.appInForeground = true
			self.updateVoicemailSubscription(core: self.mCore, reason: reason)
		}
	}

	/// Subscribes to the default account's message-summary while the app is in the foreground, and ends it otherwise.
	/// Returns true when it sent an unsubscribe. Core queue.
	@discardableResult
	func updateVoicemailSubscription(core: Core, reason: String, reconnected: Bool = false) -> Bool {
		if let event = voicemailEvent, event.subscriptionState == .Error || event.subscriptionState == .Terminated {
			Log.info("[VoicemailSubscription] Subscription for [\(voicemailIdentity ?? "")] is \(event.subscriptionState), dropping it")
			voicemailEvent = nil
			voicemailIdentity = nil
		}
		let account = core.defaultAccount
		let identity = account?.params?.identityAddress
		let action = VoicemailSubscriptionPolicy.decide(
			foreground: appInForeground,
			coreOn: core.globalState == .On,
			accountIdentity: identity?.asStringUriOnly(),
			accountRegistered: account?.state == .Ok,
			sdkMwiConfigured: account?.params?.mwiServerAddress != nil,
			subscribedIdentity: voicemailEvent == nil ? nil : voicemailIdentity,
			reconnected: reconnected)
		if action != .none || reason != "registered" {
			Log.info("[VoicemailSubscription] \(action) (\(reason)): foreground \(appInForeground), core \(core.globalState), registered \(account?.state == .Ok), held \(voicemailEvent != nil)")
		}
		switch action {
		case .none:
			return false
		case .unsubscribe:
			return endVoicemailSubscription(reason: reason)
		case .resubscribe:
			endVoicemailSubscription(reason: reason)
			if let identity { startVoicemailSubscription(core: core, identity: identity, reason: reason) }
			return false
		case .subscribe:
			if let identity { startVoicemailSubscription(core: core, identity: identity, reason: reason) }
			return false
		}
	}

	private func startVoicemailSubscription(core: Core, identity: Address, reason: String) {
		do {
			let event = try core.createSubscribe(resource: identity, event: "message-summary",
												 expires: CoreContext.voicemailSubscribeExpires)
			event.addCustomHeader(name: "Accept", value: "application/simple-message-summary")
			let delegate = EventDelegateStub(onNotifyReceived: { [weak self] (event: Event, content: Content?) in
				guard let self, event.getCobject == self.voicemailEvent?.getCobject else {
					Log.warn("[VoicemailSubscription] NOTIFY for a subscription that was ended, ignoring it")
					return
				}
				guard let content, let mwi = try? Factory.Instance.createMessageWaitingIndicationFromContent(content: content) else {
					Log.warn("[VoicemailSubscription] NOTIFY with no message summary in it")
					return
				}
				self.handleMessageWaitingIndication(core: core, mwi: mwi, fromOurSubscription: true)
			})
			event.addDelegate(delegate: delegate)
			voicemailEventDelegate = delegate
			try event.sendSubscribe(body: nil)
			voicemailEvent = event
			voicemailIdentity = identity.asStringUriOnly()
			Log.info("[VoicemailSubscription] Subscribing to message-summary for [\(identity.asStringUriOnly())], expires \(CoreContext.voicemailSubscribeExpires) s (\(reason))")
			refreshVoicemailCountFromList(identity: identity.asStringUriOnly())
		} catch {
			Log.error("[VoicemailSubscription] Could not subscribe to message-summary for [\(identity.asStringUriOnly())]: \(error) (\(reason))")
		}
	}

	@discardableResult
	private func endVoicemailSubscription(reason: String) -> Bool {
		guard let event = voicemailEvent else { return false }
		voicemailEvent = nil
		let identity = voicemailIdentity ?? ""
		voicemailIdentity = nil
		event.terminate()
		voicemailEnding = Array((voicemailEnding + [event]).suffix(4))
		Log.info("[VoicemailSubscription] Unsubscribing from message-summary for [\(identity)] (\(reason))")
		return true
	}

	/// A message-summary NOTIFY: an out-of-dialog one (onMessageWaitingIndicationChanged), or one for the app's own
	/// subscription, which the SDK hands to that event's delegate only. Core queue.
	private func handleMessageWaitingIndication(core: Core, mwi: MessageWaitingIndication, fromOurSubscription: Bool) {
		// The voicemail list (if open) reloads from the PBX on every MWI change
		DispatchQueue.main.async {
			NotificationCenter.default.post(name: .anVoicemailMwiChanged, object: nil)
		}
		let source = fromOurSubscription ? "NOTIFY for our SUBSCRIBE" : "MWI NOTIFY"
		guard let defaultAccount = core.defaultAccount?.params?.identityAddress else { return }
		let forDefaultAccount = mwi.accountAddress.map { defaultAccount.weakEqual(address2: $0) } ?? fromOurSubscription
		if mwi.hasMessageWaiting() {
			let summaries = mwi.summaries
			Log.info("[CoreContext][onMessageWaitingIndicationChanged] \(source) received, messages are waiting (\(summaries.count) summaries, new \(summaries.first?.nbNew ?? 0))")
			guard forDefaultAccount, let summary = summaries.first else { return }
			let count = Int(summary.nbNew)
			VoicemailCountCache().save(count, identity: defaultAccount.asStringUriOnly())
			DispatchQueue.main.async {
				withAnimation {
					SharedMainViewModel.shared.waitingMessageCount = count
					SharedMainViewModel.shared.voicemailNewCount = count
				}
			}
		} else {
			// The PBX answers a new SUBSCRIBE at once with "Messages-Waiting: no" and no count before it knows the
			// mailbox; a real update always carries "Voice-Message: new/old". That first answer must not hide the count.
			if mwi.summaries.isEmpty {
				Log.info("[CoreContext][onMessageWaitingIndicationChanged] \(source) received with no count, keeping the last count")
				return
			}
			Log.info("[CoreContext][onMessageWaitingIndicationChanged] \(source) received, no message is waiting")
			if forDefaultAccount || mwi.accountAddress == nil {
				VoicemailCountCache().save(0, identity: defaultAccount.asStringUriOnly())
			}
			DispatchQueue.main.async {
				withAnimation {
					SharedMainViewModel.shared.waitingMessageCount = 0
					if forDefaultAccount || mwi.accountAddress == nil {
						SharedMainViewModel.shared.voicemailNewCount = 0
					}
				}
			}
		}
	}

	/// Where this device has the voicemail list, its count of new messages is the current one: shown on every
	/// subscription, so the banner is right on open even when the PBX's NOTIFY carries no count.
	private func refreshVoicemailCountFromList(identity: String) {
		guard VoicemailApiConfig.from(core: mCore) != nil else { return }
		VoicemailService.shared.list { result in
			guard case .success(let list) = result else { return }
			Log.info("[VoicemailSubscription] Voicemail list says [\(list.new)] new")
			VoicemailCountCache().save(list.new, identity: identity)
			DispatchQueue.main.async {
				withAnimation {
					SharedMainViewModel.shared.waitingMessageCount = list.new
					SharedMainViewModel.shared.voicemailNewCount = list.new
				}
			}
		}
	}

	/// The last count the PBX sent for the default account, shown at once while the new subscription is set up. Core
	/// queue.
	private func showCachedVoicemailCount(core: Core) {
		guard let identity = core.defaultAccount?.params?.identityAddress?.asStringUriOnly(),
			  let count = VoicemailCountCache().load(identity: identity), count > 0 else { return }
		Log.info("[VoicemailSubscription] Showing the last voicemail count [\(count)] until the PBX sends the current one")
		DispatchQueue.main.async {
			if SharedMainViewModel.shared.waitingMessageCount == 0 {
				SharedMainViewModel.shared.waitingMessageCount = count
			}
			if SharedMainViewModel.shared.voicemailNewCount == 0 {
				SharedMainViewModel.shared.voicemailNewCount = count
			}
		}
	}
	
	func recordRemotePushTokenForwarded(_ token: String) {
		dispatchPrecondition(condition: .onQueue(coreQueue))
		pushPridCoordinator.recordRemoteTokenForwarded(token)
	}

	/// Inspects the account-level push parameters registered after `.Ok` and logs a safely
	/// redacted diagnostic (and performs at most one deferred, bounded remote-token re-apply
	/// per start cycle when a remote-healable `pn-prid` defect is detected) (#54).
	/// Must run on coreQueue.
	private func verifyRegisteredPushPrid(core: Core, account: Account) {
		dispatchPrecondition(condition: .onQueue(coreQueue))
		guard core.pushNotificationEnabled, let params = account.params else { return }
		let voipAllowed = params.pushNotificationAllowed
		let remoteAllowed = params.remotePushNotificationAllowed
		guard voipAllowed || remoteAllowed else { return }

		// Read ONLY the account-level pn-prid (what the account's REGISTER actually carried);
		// never fall back to core.pushNotificationConfig?.prid which can hold non-wire state.
		let accountPrid = params.pushNotificationConfig?.prid
		let knownVoipLen = core.pushNotificationConfig?.voipToken?.count ?? 0
		let knownRemoteLen = core.pushNotificationConfig?.remoteToken?.count ?? 0
		let hasAnyKnownToken = knownVoipLen > 0 || knownRemoteLen > 0
		let accountKey = params.identityAddress?.asStringUriOnly() ?? account.displayName()

		let action = pushPridCoordinator.evaluate(
			accountKey: accountKey,
			prid: accountPrid,
			voipAllowed: voipAllowed,
			remoteAllowed: remoteAllowed,
			pushEnabled: core.pushNotificationEnabled,
			hasAnyKnownToken: hasAnyKnownToken
		)
		let redactedPrid = PushPridValidator.redactForLog(accountPrid)
		let meta = "(\(redactedPrid), forwardedInCycle=\(actionMetaForwarded(action)), "
			+ "allowVoip=\(voipAllowed), allowRemote=\(remoteAllowed), "
			+ "knownVoipLen=\(knownVoipLen), knownRemoteLen=\(knownRemoteLen))"

		switch action {
		case .none:
			return
		case .reapplyRemoteTokenAndRefresh(let token, let reason, _):
			Log.error(
				"[CoreContext][pn-prid] \(reason) for \(account.displayName()) \(meta); "
				+ "scheduling deferred remote push token re-apply."
			)
			coreQueue.async { [weak self] in
				guard let self = self, self.mCore.globalState == .On else { return }
				self.mCore.didRegisterForRemotePushWithStringifiedToken(deviceTokenStr: token + ":remote")
				if account.params?.pushNotificationConfig?.prid == accountPrid {
					self.mCore.refreshRegisters()
				}
			}
		case .logHealDidNotClear(let reason, _):
			Log.error(
				"[CoreContext][pn-prid] \(reason) for \(account.displayName()) \(meta); "
				+ "prior remote token self-heal did not clear defect (no further re-REGISTER will be attempted this cycle)."
			)
		case .logOnly(let reason, _):
			Log.error(
				"[CoreContext][pn-prid] \(reason) for \(account.displayName()) \(meta); "
				+ "logged only (not eligible for remote-token self-heal or no remote token known)."
			)
		}
	}

	private func actionMetaForwarded(_ action: PushPridRemediationAction) -> Bool {
		switch action {
		case .none:
			return false
		case .logOnly(_, let forwarded),
			 .logHealDidNotClear(_, let forwarded),
			 .reapplyRemoteTokenAndRefresh(_, _, let forwarded):
			return forwarded
		}
	}

	func crashForCrashlytics() {
		fatalError("Crashing app to test crashlytics")
	}
	
	/// Runs `action` on the core queue, or defers it until the core starts.
	///
	/// `synchronous` applies only when the action runs now. While dispatch is deferred the call
	/// returns immediately having only enqueued, so `synchronous: true` does not mean the action has
	/// finished - and it never runs at all if the core never starts.
	func doOnCoreQueue(synchronous: Bool = false, action: @escaping (_ core: Core) -> Void ) {
		if dispatchGate.deferIfClosed(action) { return }
		runOrDeferAgain(synchronous: synchronous, action: action)
	}

	/// The core can stop, or restart into Configuring, between the gate check and the action reaching
	/// the queue; the gate is closed by then, so the action waits for the next start instead of being
	/// dropped or run before the core is On.
	private func runOrDeferAgain(synchronous: Bool = false, action: @escaping (_ core: Core) -> Void) {
		doOnCoreQueueCoreStarted(synchronous: synchronous, ifOff: {
			if !self.dispatchGate.deferIfClosed(action) {
				Log.warn("Skipped execution: core is off")
			}
		}) { core in
			if core.globalState != .On && self.dispatchGate.deferIfClosed(action) { return }
			action(core)
		}
	}

	/// Claims the queue and opens direct dispatch in one step (DeferredDispatchGate.open): draining
	/// first would strand any action appended before the gate closes. Runs the backlog afterwards,
	/// outside the gate's lock, because a drained action may itself call doOnCoreQueue.
	///
	/// Must run on the core queue: the backlog then runs inline and in order, and anything arriving
	/// after the gate opens queues behind it. Called off-queue it would become N separate async
	/// dispatches that other work could interleave with.
	///
	/// Must not run inside a core callback, as a drained action may stop the core, which liblinphone
	/// refuses from within iterate(). The gate stays closed until it runs, so actions issued meanwhile
	/// join the backlog in order. Does nothing if the core is no longer On by then.
	private func startDispatch() {
		assert(DispatchQueue.getSpecific(key: coreQueueKey) != nil,
		       "startDispatch must run on coreQueue: the backlog runs inline and ordering depends on it")
		guard mCore.globalState == .On else { return }
		let pending = dispatchGate.open()

		if !pending.isEmpty {
			Log.info("[CoreContext] draining \(pending.count) deferred core queue action(s)")
		}
		pending.forEach { action in
			runOrDeferAgain(action: action)
		}
	}

	/// Sends callers back to deferring. Deliberately cannot open dispatch: that means claiming the
	/// queue, which is startDispatch's job, and doing it here would discard the queue unrun.
	/// Idempotent - it runs for every state other than On: three transitions on the way up
	/// (Ready, Startup, Configuring) and two on the way down (Shutdown, Off).
	private func stopDispatch() {
		dispatchGate.close()
	}
	
	func addCoreDelegateStub(delegate: CoreDelegateStub) {
		mCore.addDelegate(delegate: delegate)
	}
	func removeCoreDelegateStub(delegate: CoreDelegateStub) {
		mCore.removeDelegate(delegate: delegate)
	}
	
	func forceRemotePushToMatchVoipPushSettings(account: Account) {
		if let params = account.params, params.pushNotificationAllowed && !params.remotePushNotificationAllowed {
			Log.warn("account \(account.displayName()): VOIP and REMOTE push setting mismatch, force \(params.pushNotificationAllowed ? "enabling" : "disabling") of REMOTE Push")
			let newParams = params.clone()
			newParams?.remotePushNotificationAllowed = params.pushNotificationAllowed
			account.params = newParams
		}
	}
	
	func copyDatabaseFileToDocumentsDirectory() {
		if let rcDir = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: SharedMainViewModel.appGroupName)?
			.appendingPathComponent("Library/Application Support/linphone") {
			let rcFileUrl = rcDir.appendingPathComponent("linphone.db")
			let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
			if directory != nil {
				do {
					if FileManager.default.fileExists(atPath: directory!.appendingPathComponent("linphone.db").path) {
						try FileManager.default.removeItem(at: directory!.appendingPathComponent("linphone.db"))
					}
					try FileManager.default.copyItem(at: rcFileUrl, to: directory!.appendingPathComponent("linphone.db"))
				} catch {
					print("Error: ", error)
				}
			}
		}
	}

	func startObservingMDMConfigurationUpdates() {
		NotificationCenter.default.addObserver(
			self,
			selector: #selector(mdmConfigDidChange),
			name: UserDefaults.didChangeNotification,
			object: nil
		)
	}

	@objc private func mdmConfigDidChange() {
		guard MDMManager.shared.managedConfigChangedSinceLastCheck() else { return }
		CoreContext.shared.doOnCoreQueue { core in
			MDMManager.shared.applyMdmConfigToCore(core: core)
		}
	}

	func migrateIfNeeded(from old: String, to new: String, block: () -> Void) {
		let last = UserDefaults.standard.string(forKey: "lastMigrationVersion") ?? "0"

		if last.compare(new, options: .numeric) == .orderedAscending {
			block()
			UserDefaults.standard.set(new, forKey: "lastMigrationVersion")
		}
	}
	
	/// [app] key: the one-time removal of groups the server never confirmed has run
	static let groupRepairKey = "group_repair_r5"
	/// [app] key: conf-ids of moved group-server 1-1 conversations the app ended on the server (space separated)
	static let movedRoomsLeftKey = "moved_rooms_left"
	private var movedRoomsLeaving = Set<String>()

	/// Before the core starts: texts of 1-1 conversations on the group server go to the PBX conversation of the same
	/// number, and groups the server never confirmed are removed, once (ConversationAliasMerger.repairGroupServerRooms).
	private func repairGroupServerRooms(dbPath: String, scheme: String) {
		guard let config = mCore.config else { return }
		let left = Set(config.getString(section: "app", key: CoreContext.movedRoomsLeftKey, defaultString: "")
			.split(separator: " ").map(String.init))
		let removeGroups = !config.getBool(section: "app", key: CoreContext.groupRepairKey, defaultValue: false)
		let started = Date()
		do {
			let result = try ConversationAliasMerger.repairGroupServerRooms(
				dbPath: dbPath, preferredScheme: scheme, leftConfIds: left, removeUnconfirmedGroups: removeGroups)
			if let skip = result.skipReason {
				Log.info("[CoreContext] Group server repair skipped (\(skip))")
				return
			}
			if removeGroups { config.setBool(section: "app", key: CoreContext.groupRepairKey, value: true) }
			ConversationAliasMerger.toEnd = result.toEnd
			// the ones ended before are gone now
			config.setString(section: "app", key: CoreContext.movedRoomsLeftKey, value: "")
			if result.markedRooms + result.removedMovedRooms + result.removedUnconfirmedGroups > 0 {
				Log.info("[CoreContext] Group server repair: \(result.movedMessages) text(s) of \(result.movedRooms) 1-1 conversation(s) "
						 + "moved to the PBX (\(result.createdPbxRooms) created), \(result.markedRooms) to end on the server, "
						 + "\(result.removedMovedRooms) ended ones removed, \(result.removedUnconfirmedGroups) never confirmed group(s) removed "
						 + "(\(Int(Date().timeIntervalSince(started) * 1000)) ms)")
			}
		} catch {
			Log.error("[CoreContext] Group server repair failed (rolled back): \(error)")
		}
	}

	/// Registered: ends on the group server the 1-1 conversations whose texts moved to the PBX conversation (the
	/// bridge holds texts for them) and deletes them. A room whose leave does not complete stays in the database
	/// (the SDK deletes it only when the leave session ends); its conf-id is kept, so the repair at the next start
	/// removes it. Core queue.
	func leaveMovedConferenceRooms(core: Core) {
		let toEnd = ConversationAliasMerger.toEnd
		guard !toEnd.isEmpty, let config = core.config else { return }
		var left = config.getString(section: "app", key: CoreContext.movedRoomsLeftKey, defaultString: "")
			.split(separator: " ").map(String.init)
		var ended = 0
		for (confId, addresses) in toEnd where !movedRoomsLeaving.contains(confId) {
			guard let peer = try? Factory.Instance.createAddress(addr: addresses.peer),
				  let local = try? Factory.Instance.createAddress(addr: addresses.local),
				  let room = core.searchChatRoom(params: nil as ConferenceParams?, localAddr: local, remoteAddr: peer, participants: nil),
				  LinphoneUtils.isOneToOneOnConferenceServer(room) else { continue }
			// a room of an account that is not registered cannot be left now: at its registration
			if let account = room.account, account.state != .Ok { continue }
			movedRoomsLeaving.insert(confId)
			if !left.contains(confId) { left.append(confId) }
			core.deleteChatRoom(chatRoom: room)
			ended += 1
		}
		guard ended > 0 else { return }
		config.setString(section: "app", key: CoreContext.movedRoomsLeftKey, value: left.suffix(100).joined(separator: " "))
		Log.info("[CoreContext] Ending \(ended) 1-1 conversation(s) on the group server, their texts are in the PBX conversations")
	}

	func runMigration() {
		// Migration
		let currentVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
		let lastMigration = UserDefaults.standard.string(forKey: "lastMigrationVersion") ?? "0"
		
		if lastMigration.compare("6.2.0", options: .numeric) == .orderedAscending &&
			currentVersion.compare("6.2.0", options: .numeric) != .orderedAscending {
			
			self.runMigration620()
			
			UserDefaults.standard.set("6.2.0", forKey: "lastMigrationVersion")
		}

		// Seed +6 dB mic gain default once for existing installs without overwriting user adjustments (#38),
		// and replace legacy Belledonne update-check URLs with Accelerate Networks' server (#29 / #8).
		doOnCoreQueueCoreStarted { core in
			if AudioGainConfig.seedDefaultMicGainIfUnset(core: core) {
				Log.info("[CoreContext] Seeded default mic_gain_db=[\(AudioGainConfig.defaultMicGainDb)] dB")
			}
			if let config = core.config, CorePreferences.migrateLegacyUpdateCheckServerUrl(config: config) {
				Log.info("[CoreContext] Replaced legacy update check server URL with Accelerate Networks server")
			}
		}
	}
	
	func runMigration600() {
		self.mCore.config!.setBool(section: "sip", key: "auto_answer_replacing_calls", value: false)
		self.mCore.config!.setBool(section: "sip", key: "deliver_imdn", value: false)
		self.mCore.config!.setString(section: "misc", key: "file_transfer_server_url", value: "https://files.linphone.org:443/http-file-transfer-server/hft.php")
		self.mCore.config!.setString(section: "misc", key: "version_check_url_root", value: "https://download.linphone.org/releases")
		
		self.mCore.imdnToEverybodyThreshold = 1
		self.imdnToEverybodyThreshold = self.mCore.imdnToEverybodyThreshold == 1
	}
	
	func runMigration620() {
		doOnCoreQueueCoreStarted { core in
			self.mCore.chatMessageFilesDeletionEnabled = true
			Log.info("[CoreContext] Core is allowed to automatically delete files from previously logged directories when a chat message is deleted")
		}
	}
}

enum AppServices {
	private static var _config: Config?
	private static let configLock = NSLock()

	static var configIfAvailable: Config? {
		configLock.lock()
		defer { configLock.unlock() }

		if let existing = _config {
			return existing
		}

		setupConfigIfNeeded()

		_config = Config.newForSharedCore(
			appGroupId: Bundle.main.object(forInfoDictionaryKey: "APP_GROUP_NAME") as? String
			?? {
				fatalError("APP_GROUP_NAME not defined in Info.plist")
			}(),
			configFilename: "linphonerc",
			factoryConfigFilename: FileUtil.bundleFilePath("linphonerc-factory")
		)

		return _config
	}

	static var config: Config {
		guard let config = configIfAvailable else {
			fatalError("AppServices.config accessed before it was available")
		}
		return config
	}
	
	static func setupConfigIfNeeded() {
		Log.info("Checking if linphonerc file exists already. If not, creating one as a copy of linphonerc-default")
		if let rcDir = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: SharedMainViewModel.appGroupName)?
			.appendingPathComponent("Library/Preferences/linphone") {
			let rcFileUrl = rcDir.appendingPathComponent("linphonerc")
			if !FileManager.default.fileExists(atPath: rcFileUrl.path) {
				do {
					try FileManager.default.createDirectory(at: rcDir, withIntermediateDirectories: true)
					if let pathToDefaultConfig = Bundle.main.path(forResource: "linphonerc-default", ofType: nil) {
						try FileManager.default.copyItem(at: URL(fileURLWithPath: pathToDefaultConfig), to: rcFileUrl)
						Log.info("Successfully copied linphonerc-default configuration")
					}
				} catch let error {
					Log.error("Failed to copy default linphonerc file: \(error.localizedDescription)")
				}
			} else {
				Log.info("Found existing linphonerc file, skip copying of linphonerc-default configuration")
			}
		}
	}
	
	static func resetConfig() {
		if let rcDir = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: SharedMainViewModel.appGroupName)?
			.appendingPathComponent("Library/Preferences/linphone") {
			let rcFileUrl = rcDir.appendingPathComponent("linphonerc")
			do {
				try FileManager.default.createDirectory(at: rcDir, withIntermediateDirectories: true)
				if let pathToDefaultConfig = Bundle.main.path(forResource: "linphonerc-default", ofType: nil) {
					configLock.lock()
					let existingConfig = _config
					configLock.unlock()

					let replaceFile: () throws -> Void = {
						if FileManager.default.fileExists(atPath: rcFileUrl.path) {
							try FileManager.default.removeItem(at: rcFileUrl)
						}
						try FileManager.default.copyItem(at: URL(fileURLWithPath: pathToDefaultConfig), to: rcFileUrl)
						Log.info("Successfully copied linphonerc-default configuration")
					}

					if let existingConfig = existingConfig {
						// Keep the single shared Config and CorePreferences instances (#72):
						// replacing _config or corePreferences splits settings from mCore.config
						// and avoids reassigning static corePreferences off the main thread.
						try reloadConfigInPlace(
							config: existingConfig,
							preferences: corePreferences,
							userConfigPath: rcFileUrl.path,
							factoryConfigPath: FileUtil.bundleFilePath("linphonerc-factory"),
							replaceFile: replaceFile
						)
					} else {
						try replaceFile()
						let _ = configIfAvailable
					}
				}
			} catch let error {
				Log.error("Failed to copy default linphonerc file: \(error.localizedDescription)")
			}
		}
	}

	/// Replaces the backing config file on disk and reloads the existing `Config` and
	/// `CorePreferences` in place so callers and `Core` continue sharing one `Config` (#72).
	/// Re-applies `linphonerc-factory` (which `config.reload()` clears) followed by the user
	/// config file so `user > factory` precedence matches initial construction.
	static func reloadConfigInPlace(
		config: Config,
		preferences: CorePreferences,
		userConfigPath: String? = nil,
		factoryConfigPath: String? = nil,
		replaceFile: () throws -> Void
	) throws {
		try replaceFile()
		config.reload()
		if let factoryConfigPath = factoryConfigPath, !factoryConfigPath.isEmpty {
			try config.readFile(filename: factoryConfigPath)
		}
		if let userConfigPath = userConfigPath, !userConfigPath.isEmpty {
			try config.readFile(filename: userConfigPath)
		}
		preferences.reloadFromConfig()
	}

	// Note: never access `corePreferences` while holding `configLock` (lazy init reads `config`).
	static let corePreferences = CorePreferences(config: config)
}

// swiftlint:enable line_length
// swiftlint:enable cyclomatic_complexity
// swiftlint:enable identifier_name

extension CoreContext {
	// Our provisioning template used to give every device this same [misc] uuid, so every phone registered
	// with the same +sip.instance (and GRUU): two devices on one extension replaced each other's binding.
	// Replace it with an id made once for this install, kept in [app] so a provisioning that still sends the
	// shared one can't make the device change identity on every launch. The Core reads [misc] uuid right
	// after GlobalState.Startup, including when remote provisioning restarts it.
	static func forgetSharedInstanceId(core: Core) {
		let sharedUuid = "317971da-65c4-419f-a0ca-69fe26523e2b"
		guard let config = core.config,
			  config.getString(section: "misc", key: "uuid", defaultString: "") == sharedUuid else { return }

		var own = config.getString(section: "app", key: "instance_uuid", defaultString: "")
		if own.isEmpty || own == sharedUuid {
			own = UUID().uuidString.lowercased()
			config.setString(section: "app", key: "instance_uuid", value: own)
		}
		Log.warn("[CoreContext] [misc] uuid is the one our provisioning gave every device, using this install's own [\(own)]")
		config.setString(section: "misc", key: "uuid", value: own)
		_ = try? config.sync()
	}

	// The config sits in the app group, which device backups include, so restoring a backup onto a new
	// iPhone would bring the old phone's [misc] uuid along and both would register as the same device.
	// identifierForVendor is not carried over by a restore: remember it next to the id, and when it
	// changed, give this install a new id. The first launch after this update only records it.
	static func renewInstanceIdAfterRestore(core: Core, vendorId: String?) {
		guard let config = core.config else { return }
		renewInstanceIdAfterRestore(config: config, vendorId: vendorId)
	}

	/// The SDK keeps each account's REGISTER Call-ID in this section, so that a new registration replaces the
	/// PBX's row for the last one, whichever path (tunnel or direct) each went through.
	static let registerCallIdSection = "an_register_call_id"

	static func renewInstanceIdAfterRestore(config: Config, vendorId: String?) {
		guard let vendorId = vendorId, !vendorId.isEmpty else { return }
		let key = "instance_uuid_vendor"
		let recorded = config.getString(section: "app", key: key, defaultString: "")
		if recorded == vendorId { return }
		if !recorded.isEmpty && !config.getString(section: "misc", key: "uuid", defaultString: "").isEmpty {
			let fresh = UUID().uuidString.lowercased()
			Log.warn("[CoreContext] This install was restored onto another device, using a new instance id [\(fresh)]")
			config.setString(section: "app", key: "instance_uuid", value: fresh)
			config.setString(section: "misc", key: "uuid", value: fresh)
		}
		if !recorded.isEmpty {
			// The old phone may still register with the Call-IDs that came along, and two phones on one Call-ID
			// would replace each other's row on the PBX: this install starts its own at its first REGISTER.
			config.cleanSection(section: registerCallIdSection)
		}
		config.setString(section: "app", key: key, value: vendorId)
		_ = try? config.sync()
	}

	// A provisioning link belongs to one device row in FusionPBX, but people reuse one link on several phones,
	// and then every phone shares that row (its log upload, voicemail and file upload tokens). Send this
	// install's +sip.instance with every provisioning request, so the server can give each install its own row.
	// Runs at GlobalState.Startup, before the Core reads [misc] uuid and before remote provisioning starts.
	static func announceInstanceToProvisioning(core: Core) {
		guard let config = core.config else { return }
		var own = config.getString(section: "misc", key: "uuid", defaultString: "")
		if own.hasPrefix("urn:uuid:") { own = String(own.dropFirst("urn:uuid:".count)) }
		if own.isEmpty {
			own = UUID().uuidString.lowercased()
			config.setString(section: "misc", key: "uuid", value: own)
			config.setString(section: "app", key: "instance_uuid", value: own)
		}
		// We set no other provisioning header, so clearing first keeps exactly one copy across launches
		core.clearProvisioningHeaders()
		core.addProvisioningHeader(headerName: "X-AN-Instance", value: own)
		_ = try? config.sync()
	}
}

/// A chat message the SDK never finishes sending stayed "sending" until the app restarted: a MESSAGE answered 401
/// without a challenge (the PBX's answer to a stale nonce after a few idle minutes) or with one no stored credentials
/// match is parked as waiting for authentication, with no timeout, and the SDK refuses to send a message again
/// while it is in progress. A message still Idle or InProgress `timeout` seconds after it was sent (longer than the
/// 32 s SIP transaction timeout) is shown as failed, and resending it sends a copy and deletes the stuck one.
final class MessageSendWatchdog {
	static let shared = MessageSendWatchdog()
	static let timeout: TimeInterval = 45
	/// Posted on the main queue; userInfo["id"]: the message id
	static let stuckNotification = Notification.Name("anMessageSendStuck")
	private static let TAG = "[MessageSendWatchdog]"

	private let lock = NSLock()
	private var stuckIds = Set<String>()
	private var delegate: CoreDelegate?

	/// Once, on the core queue.
	func attach(core: Core) {
		guard delegate == nil else { return }
		let stub = CoreDelegateStub(onMessageSent: { (_: Core, _: ChatRoom, message: ChatMessage) in
			self.watch(message)
		})
		core.addDelegate(delegate: stub)
		delegate = stub
	}

	/// True for a message still Idle or InProgress after the timeout. Any queue.
	func isStuck(_ message: ChatMessage) -> Bool {
		let state = message.state
		guard state == .InProgress || state == .Idle else { return false }
		lock.lock()
		defer { lock.unlock() }
		return stuckIds.contains(message.messageId)
	}

	private func watch(_ message: ChatMessage) {
		let id = message.messageId
		guard !id.isEmpty else { return }
		lock.lock()
		stuckIds.remove(id)
		lock.unlock()
		coreQueue.asyncAfter(deadline: .now() + MessageSendWatchdog.timeout) {
			let state = message.state
			guard state == .InProgress || state == .Idle else { return }
			self.lock.lock()
			self.stuckIds.insert(id)
			self.lock.unlock()
			Log.warn("\(MessageSendWatchdog.TAG) Message still \(state) after \(Int(MessageSendWatchdog.timeout)) s, showing it as not delivered")
			DispatchQueue.main.async {
				NotificationCenter.default.post(name: MessageSendWatchdog.stuckNotification, object: nil, userInfo: ["id": id])
			}
		}
	}

	/// Sends a new message with the text and files of a stuck one, then deletes the stuck one. False (and nothing
	/// changed) when a part of it cannot be copied. Core queue.
	func sendCopy(of message: ChatMessage, in chatRoom: ChatRoom) -> Bool {
		guard let copy = try? chatRoom.createEmptyMessage() else { return false }
		for content in message.contents {
			if content.isText {
				copy.addUtf8TextContent(text: content.utf8Text ?? "")
			} else if let path = content.filePath, !path.isEmpty, FileManager.default.fileExists(atPath: path),
					  let fileContent = try? Factory.Instance.createContent() {
				fileContent.type = content.type
				fileContent.subtype = content.subtype
				fileContent.name = content.name
				fileContent.filePath = path
				copy.addFileContent(content: fileContent)
			} else {
				Log.warn("\(MessageSendWatchdog.TAG) A part of the stuck message cannot be copied, not sending it again")
				return false
			}
		}
		lock.lock()
		stuckIds.remove(message.messageId)
		lock.unlock()
		copy.send()
		chatRoom.deleteMessage(message: message)
		Log.info("\(MessageSendWatchdog.TAG) Stuck message sent again as a new message")
		return true
	}
}

/// How long the background stop keeps the core on for the subscriptions it ended: until every unsubscribe has its
/// final answer (as `tracker` sees it), at most `seconds` from `started`, when the unsubscribes were queued. Without a
/// tracker, or when the tracker sees none of the SDK's lines, it waits the full `seconds`.
struct SubscriptionDrain {
	let started: Date
	let seconds: TimeInterval
	var tracker: UnsubscribeTracker?

	func shouldWait(now: Date) -> Bool {
		guard now.timeIntervalSince(started) < seconds else { return false }
		return !(tracker?.counts.settled ?? false)
	}
}

/// Follows the unsubscribes the core sends when it is about to stop, through the SDK's own log lines: the SDK has no
/// API that says when an in-dialog SUBSCRIBE was answered. The friend's state does not change, ending an Event marks
/// it terminated at once, and the dialog is deleted both on the answer and when the stop drops the request unsent.
///
/// A request can sit unsent for a while: when the connection's DNS lifetime has passed, the next request makes the
/// SDK look the proxy's name up again (SRV, then A) and holds everything queued on that connection meanwhile, even
/// though the connection itself is up. Stopping the core then drops them all, and the PBX keeps every dialog.
///
/// Lines followed (belle-sip, message level):
/// - `Dialog [D]: now updated by transaction [T].` then `belle_sip_dialog_schedule_expiration() dialog=D
///   expires_value=0`: T is an Expires 0 request on dialog D, created and queued;
/// - `Changing [client] [SUBSCRIBE] transaction [T], from state [A] to [B]`: TRYING or PROCEEDING means sent; COMPLETED
///   or TERMINATED is a final answer (or a transport error) after it was sent, and a request dropped unsent when it
///   was never sent. A SUBSCRIBE first seen as sent (the SDK's retry after a challenge) is followed too.
/// - `Closing friend list [L] subscriptions`: the burst ran, even if no friend had a dialog to end.
/// Any thread.
final class UnsubscribeTracker {
	struct Counts: Equatable {
		/// created, not sent yet (the connection is not ready)
		var queued = 0
		/// sent, no final answer yet
		var sent = 0
		/// final answer, or a transport error, after it was sent
		var answered = 0
		/// ended before it was ever sent
		var dropped = 0
		/// friend lists whose subscriptions were closed
		var listsClosed = 0

		var total: Int { queued + sent + answered + dropped }
		/// Nothing left to wait for. Seeing nothing at all (no burst line) is not settled: the lines may not reach the
		/// app, and the caller then waits its whole cap as before.
		var settled: Bool { (total > 0 || listsClosed > 0) && queued == 0 && sent == 0 }
	}

	private enum State { case queued, sent, answered, dropped }

	private let lock = NSLock()
	private var lastTransactionOfDialog: [String: String] = [:]
	private var states: [String: State] = [:]
	private var listsClosed = 0

	var counts: Counts {
		lock.lock()
		defer { lock.unlock() }
		var counts = Counts(listsClosed: listsClosed)
		for state in states.values {
			switch state {
			case .queued: counts.queued += 1
			case .sent: counts.sent += 1
			case .answered: counts.answered += 1
			case .dropped: counts.dropped += 1
			}
		}
		return counts
	}

	private static let dialogUpdated = "Dialog ["
	private static let dialogUpdatedBy = "]: now updated by transaction ["
	private static let expirationZero = "belle_sip_dialog_schedule_expiration() dialog="
	private static let subscribeTransaction = "Changing [client] [SUBSCRIBE] transaction ["
	private static let listClosing = "Closing friend list ["

	/// One SDK log line (the message only, without time or domain).
	func observe(_ line: String) {
		if line.hasPrefix(UnsubscribeTracker.dialogUpdated) {
			guard let byRange = line.range(of: UnsubscribeTracker.dialogUpdatedBy) else { return }
			let dialog = String(line[line.index(line.startIndex, offsetBy: UnsubscribeTracker.dialogUpdated.count)..<byRange.lowerBound])
			guard let transaction = UnsubscribeTracker.bracketed(line[byRange.upperBound...]) else { return }
			lock.lock()
			lastTransactionOfDialog[dialog] = transaction
			lock.unlock()
		} else if line.hasPrefix(UnsubscribeTracker.expirationZero) {
			guard line.hasSuffix(" expires_value=0") else { return }
			let rest = line.dropFirst(UnsubscribeTracker.expirationZero.count)
			guard let space = rest.firstIndex(of: " ") else { return }
			let dialog = String(rest[..<space])
			lock.lock()
			// the same line comes again when the answer arrives: the transaction is already followed then
			if let transaction = lastTransactionOfDialog[dialog], states[transaction] == nil {
				states[transaction] = .queued
			}
			lock.unlock()
		} else if line.hasPrefix(UnsubscribeTracker.subscribeTransaction) {
			let rest = line.dropFirst(UnsubscribeTracker.subscribeTransaction.count)
			guard let close = rest.firstIndex(of: "]"),
				  let toRange = rest.range(of: " to [") else { return }
			let transaction = String(rest[..<close])
			guard let target = UnsubscribeTracker.bracketed(rest[toRange.upperBound...]) else { return }
			lock.lock()
			defer { lock.unlock() }
			switch target {
			case "TRYING", "PROCEEDING":
				if states[transaction] == nil || states[transaction] == .queued { states[transaction] = .sent }
			case "COMPLETED", "TERMINATED":
				switch states[transaction] {
				case .queued: states[transaction] = .dropped
				case .sent: states[transaction] = .answered
				default: break
				}
			default:
				break
			}
		} else if line.hasPrefix(UnsubscribeTracker.listClosing) && line.hasSuffix("subscriptions") {
			lock.lock()
			listsClosed += 1
			lock.unlock()
		}
	}

	private static func bracketed(_ text: Substring) -> String? {
		guard let close = text.firstIndex(of: "]") else { return nil }
		let value = text[..<close]
		return value.isEmpty ? nil : String(value)
	}
}

/// When the app holds its own message-summary subscription: only while the UI is in the foreground (a push or
/// background launch never subscribes), for the default account, and not when the account has an MWI server set (the
/// SDK then subscribes itself).
enum VoicemailSubscriptionPolicy {
	enum Action: Equatable {
		case none, subscribe, unsubscribe, resubscribe
	}

	/// `subscribedIdentity` is the identity of the subscription held now, nil if none. `reconnected` means the account
	/// registered again after losing its connection, so a subscription made on the old connection is started over.
	static func decide(foreground: Bool, coreOn: Bool, accountIdentity: String?, accountRegistered: Bool,
					   sdkMwiConfigured: Bool, subscribedIdentity: String?, reconnected: Bool) -> Action {
		let wanted = foreground && coreOn && !(accountIdentity ?? "").isEmpty && !sdkMwiConfigured
		guard wanted else { return subscribedIdentity != nil ? .unsubscribe : .none }
		if let subscribedIdentity, subscribedIdentity != accountIdentity {
			return accountRegistered ? .resubscribe : .unsubscribe
		}
		// Not registered (yet, or the connection is lost): keep what there is, the next registration decides
		guard accountRegistered else { return .none }
		if subscribedIdentity == nil { return .subscribe }
		return reconnected ? .resubscribe : .none
	}
}

/// The last voicemail count per account identity, in the main app's own defaults
struct VoicemailCountCache {
	var defaults: UserDefaults = .standard
	private static let prefix = "voicemail_count."

	func save(_ count: Int, identity: String) {
		guard !identity.isEmpty else { return }
		defaults.set(max(0, count), forKey: VoicemailCountCache.prefix + identity)
	}

	func load(identity: String) -> Int? {
		guard !identity.isEmpty, defaults.object(forKey: VoicemailCountCache.prefix + identity) != nil else { return nil }
		return defaults.integer(forKey: VoicemailCountCache.prefix + identity)
	}
}
