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

import SwiftUI
import linphonesw
import UserNotifications
import Intents
import PushKit

let accountTokenNotification = Notification.Name("AccountCreationTokenReceived")
var displayedChatroomPeerAddr: String?

/// Where a stashed remote push token is delivered. CoreContext conforms; tests use a fake (#38).
protocol RemotePushTokenSink: AnyObject {
	/// Hands `token` to the core. Calls `completion` on the main queue once the core has it. It may never
	/// be called if the delivery is dropped (e.g. the core never starts); the token then stays stashed.
	func deliverRemotePushToken(_ token: String, completion: @escaping () -> Void)
}

/// Holds the latest APNs token until a core is attached, then forwards it once (#35, #36, #37).
/// Main-actor isolated: APNs callbacks and SwiftUI attach calls both arrive on the main thread, and the
/// core-queue completion hops back to main before touching this state.
@MainActor
final class RemotePushTokenForwarder {
	private(set) var pendingToken: String?
	private var sink: RemotePushTokenSink?
	/// The token handed to the current sink whose completion hasn't come back yet.
	private var inFlightToken: String?

	/// Attaching the same sink again is a no-op, so repeated .onAppear calls deliver once.
	/// A different sink gets the pending token even if a delivery to the old one never completed.
	func attach(_ newSink: RemotePushTokenSink) {
		if sink === newSink { return }
		sink = newSink
		inFlightToken = nil
		forward()
	}

	/// A newer token replaces any pending one; only the newest is delivered.
	func receive(token: String) {
		pendingToken = token
		forward()
	}

	private func forward() {
		guard let sink = sink, let token = pendingToken, token != inFlightToken else { return }
		inFlightToken = token
		sink.deliverRemotePushToken(token) { [weak self] in
			guard let self = self else { return }
			if self.inFlightToken == token {
				self.inFlightToken = nil
			}
			// A newer token may have arrived meanwhile; keep it
			if self.pendingToken == token {
				self.pendingToken = nil
			}
		}
	}
}

extension CoreContext: RemotePushTokenSink {
	func deliverRemotePushToken(_ token: String, completion: @escaping () -> Void) {
		doOnCoreQueue { core in
			Log.info("Forwarding remote push token to core")
			self.recordRemotePushTokenForwarded(token)
			core.didRegisterForRemotePushWithStringifiedToken(deviceTokenStr: token + ":remote")
			DispatchQueue.main.async {
				completion()
			}
		}
	}
}

@MainActor
class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
	
	var launchNotificationCallId: String?
	var launchNotificationPeerAddr: String?
	var launchNotificationLocalAddr: String?
	
	/// Set through attach(coreContext:), never directly (#37).
	private(set) var coreContext: CoreContext?
 	var navigationManager: NavigationManager?
	
	private let pushTokenForwarder = RemotePushTokenForwarder()

	/// Hands the app's CoreContext to the delegate and delivers any stashed push token to it.
	/// Idempotent: the SwiftUI .onAppear call sites run it on every appearance.
	func attach(coreContext: CoreContext) {
		if self.coreContext !== coreContext {
			self.coreContext = coreContext
		}
		pushTokenForwarder.attach(coreContext)
	}

	func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
		let tokenStr = deviceToken.map { String(format: "%02.2hhx", $0) }.joined()
		Log.info("Received remote push token : \(tokenStr.prefix(8))...")
		pushTokenForwarder.receive(token: tokenStr)
	}
	
	func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
		Log.error("Failed to register for push notifications : \(error.localizedDescription)")
	}
	
	func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any], fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
		Log.info("Received background push notification, payload = \(userInfo.description)")
		let creationToken = (userInfo["customPayload"] as? NSDictionary)?["token"] as? String
		if let creationToken = creationToken {
			NotificationCenter.default.post(name: accountTokenNotification, object: nil, userInfo: ["token": creationToken])
		}
		
		completionHandler(UIBackgroundFetchResult.newData)
	}
					 
	func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
		// Set up notifications
		UNUserNotificationCenter.current().delegate = self

		// Background and VoIP push launches never present a window, so no .onAppear attaches the
		// CoreContext and a stashed push token would never reach the core (#42). Attach it here
		// as soon as it exists, without forcing its creation (it needs the shared config).
		NotificationCenter.default.addObserver(self, selector: #selector(onCoreContextInstantiated), name: CoreContext.didInstantiateNotification, object: nil)
		attachSharedCoreContextIfInstantiated()

		// Daily debug log upload; must be registered before launch ends
		AutoLogUploader.registerBackgroundTask()

		return true
	}

	@objc private func onCoreContextInstantiated() {
		attachSharedCoreContextIfInstantiated()
	}

	private func attachSharedCoreContextIfInstantiated() {
		if CoreContext.isInstantiated {
			attach(coreContext: CoreContext.shared)
		}
	}
	
	// Called when the user interacts with the notification
	func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
		let userInfo = response.notification.request.content.userInfo
		
		if let callId = userInfo["CallId"] as? String, let rawPeerAddr = userInfo["peer_addr"] as? String, let localAddr = userInfo["local_addr"] as? String {
			let peerAddr = ConversationAliasMerger.resolvePeerAlias(rawPeerAddr)
			if self.navigationManager != nil {
				self.navigationManager!.selectedCallId = callId
				self.navigationManager!.peerAddr = peerAddr
				self.navigationManager!.localAddr = localAddr
			} else {
				launchNotificationCallId = callId
				launchNotificationPeerAddr = peerAddr
				launchNotificationLocalAddr = localAddr
			}
		}
		
		completionHandler()
	}
	
	// Display notifications on foreground
	func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
		let userInfo = notification.request.content.userInfo
		Log.info("Received push notification in foreground, payload= \(userInfo)")

		// Hold For Me alert (call assist): the app rings for it itself, the banner says why.
		if notification.request.identifier == CallAssistAlerter.notificationId {
			completionHandler([.banner, .list])
			return
		}

		// Voicemail pushes come with every voicemail subscription refresh (app launch, reconnect); with the app open
		// the voicemail list is right there, so no banner.
		if let aps = userInfo["aps"] as? [String: Any], let alert = aps["alert"] as? [String: Any],
		   (alert["loc-key"] as? String) == "MWI_NOTIFY_STR" {
			Log.info("Voicemail push while the app is open, not showing a banner")
			completionHandler([])
			return
		}

		let rawPeerAddr = userInfo["peer_addr"] as? String
		let strPeerAddr = rawPeerAddr.map { ConversationAliasMerger.resolvePeerAlias($0) }

		// A chat push the notification extension could not resolve (group invite, or a message it could not fetch in
		// time) often lands only after the app came to the front. The running app joins the group and shows the
		// message itself, so this late generic banner is only noise.
		if strPeerAddr == nil {
			// Resolved messages carry peer_addr (set by the extension); chat pushes from the server carry call-id
			// or, for a group invite, chat-room-addr.
			let isGroupInvite = !((userInfo["chat-room-addr"] as? String) ?? "").isEmpty
			let isChatPush = !((userInfo["call-id"] as? String) ?? "").isEmpty
			if isGroupInvite || isChatPush {
				Log.info("Unresolved chat push while the app is open, not showing a banner")
				completionHandler([])
				return
			}
		}

		if strPeerAddr == nil {
			guard let coreContext = coreContext else {
				completionHandler([.banner, .sound])
				return
			}
			coreContext.doOnCoreQueue { _ in
				// Do not disturb (#22): show the notification, without its sound.
				if DoNotDisturbPolicy.playsMessageSound(doNotDisturb: AppServices.corePreferences.doNotDisturb) {
					completionHandler([.banner, .sound])
				} else {
					Log.info("Do not disturb is on, showing notification without sound")
					completionHandler([.banner])
				}
			}
		} else {
			// Only display notification if we're not in the chatroom they come from
			if displayedChatroomPeerAddr != strPeerAddr {
				if let coreContext = coreContext {
					coreContext.doOnCoreQueue { core in
						// Not searchChatRoom: it ignores the scheme, and sip: and sips: peers are different conversations.
						if 	let peerAddr = try? Factory.Instance.createAddress(addr: strPeerAddr!)
								, let chatroom = core.chatRooms.first(where: { $0.peerAddress?.weakEqual(address2: peerAddr) == true && $0.peerAddress?.secure == peerAddr.secure })
								, chatroom.muted {
							Log.info("message comes from a muted chatroom, ignore it")
							completionHandler([])
							return
						}
						// Do not disturb (#22): show the message, without its sound.
						if DoNotDisturbPolicy.playsMessageSound(doNotDisturb: AppServices.corePreferences.doNotDisturb) {
							completionHandler([.banner, .sound])
						} else {
							Log.info("Do not disturb is on, showing message notification without sound")
							completionHandler([.banner])
						}
					}
				}
			}
		}
	}
	
	func application(_ application: UIApplication,
					 continue userActivity: NSUserActivity,
					 restorationHandler: @escaping ([UIUserActivityRestoring]?) -> Void) -> Bool {
		
		guard let interaction = userActivity.interaction,
			  let intent = interaction.intent as? INStartCallIntent,
			  let person = intent.contacts?.first,
			  let number = person.personHandle?.value else { return false }

		let isVideo = intent.callCapability == .videoCall
		
		Log.info("[AppDelegate][INStartCallIntent] Generic call intent received for number: \(number) isVideo: \(isVideo)")

		CoreContext.shared.doOnCoreQueue { core in
			if let address = LinphoneUtils.interpretUrl(core: core, url: number) {
				TelecomManager.shared.doCallOrJoinConf(address: address, isVideo: isVideo)
			}
		}
		
		return true
	}
	
	func applicationWillTerminate(_ application: UIApplication) {
		Log.info("IOS applicationWillTerminate")
		if let coreContext = coreContext {
			coreContext.doOnCoreQueue(synchronous: true) { core in
				Log.info("applicationWillTerminate - Stopping linphone core")
				MagicSearchSingleton.shared.destroyMagicSearch()
				if core.globalState != GlobalState.Off {
					coreContext.endSubscriptionsBeforeTermination(core: core)
					core.stop()
				} else {
					Log.info("applicationWillTerminate - Core already stopped")
				}
			}
		}
	}
}

@main
struct LinphoneApp: App {
	@UIApplicationDelegateAdaptor(AppDelegate.self) var delegate

	@State private var configAvailable = AppServices.configIfAvailable != nil
	private let earlyPushDelegate = EarlyPushkitDelegate()
	private let voipRegistry = PKPushRegistry(queue: coreQueue)

	init() {
#if DEBUG
		LinphoneApp.applyUITestMDMConfigIfNeeded()
#endif
		if !configAvailable {
			voipRegistry.delegate = earlyPushDelegate
			voipRegistry.desiredPushTypes = [.voIP]
			waitForConfig()
		} else {
			let _ = CoreContext.shared
		}
	}

#if DEBUG
	/// UI-test hook: reads `UITEST_MDM_CONFIG` (JSON) or `UITEST_MDM_CONFIG_CLEAR=1` from
	/// the launch environment and writes it to the managed config key before MDMManager runs.
	/// Only active in DEBUG builds.
	private static func applyUITestMDMConfigIfNeeded() {
		let env = ProcessInfo.processInfo.environment
		let key = "com.apple.configuration.managed"
		if env["UITEST_MDM_CONFIG_CLEAR"] == "1" {
			UserDefaults.standard.removeObject(forKey: key)
			return
		}
		guard let json = env["UITEST_MDM_CONFIG"],
			  let data = json.data(using: .utf8),
			  let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
			return
		}
		UserDefaults.standard.set(dict, forKey: key)
	}
#endif

	var body: some Scene {
		WindowGroup {
			if configAvailable {
				AppView(delegate: delegate)
			} else {
				SplashScreen(showSpinner: true)
					.onAppear {
						waitForConfig()
				}
			}
		}
	}

	private func waitForConfig() {
		if AppServices.configIfAvailable != nil {
			let _ = CoreContext.shared
			configAvailable = true
		} else {
			Log.warn("AppServices.config not available yet, retrying in 1s...")
			DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
				waitForConfig()
			}
		}
	}
}

struct AppView: View {
	@Environment(\.scenePhase) var scenePhase
	let delegate: AppDelegate

	@StateObject private var coreContext = CoreContext.shared
	@StateObject private var navigationManager = NavigationManager()
	@StateObject private var telecomManager = TelecomManager.shared
	@StateObject private var sharedMainViewModel = SharedMainViewModel.shared

	var body: some View {
		RootView(
			coreContext: coreContext,
			telecomManager: telecomManager,
			sharedMainViewModel: sharedMainViewModel,
			navigationManager: navigationManager,
			appDelegate: delegate
		)
		.environmentObject(coreContext)
		.environmentObject(navigationManager)
		.environmentObject(telecomManager)
		.environmentObject(sharedMainViewModel)
		.onChange(of: scenePhase) { newPhase in
			if !telecomManager.callInProgress {
				switch newPhase {
				case .active:
					Log.info("Entering foreground")
					coreContext.onEnterForeground()
				case .background:
					Log.info("Entering background")
					coreContext.onEnterBackground()
				default:
					break
				}
			}
		}
	}
}

/// Single-slot last-URL-wins deferral for deep links arriving before Core starts (#51).
/// Kept distinct from `CoreContext.doOnCoreQueue` (FIFO queue) and `RemotePushTokenForwarder`
/// (conditional-clear push token) because replaying multiple queued URLs back-to-back would
/// place duplicate calls or apply two provisioning configs in sequence.
struct PendingURLSlot {
	private(set) var pending: URL?

	/// Stores `url`, returning any previously unreplayed URL that was overwritten.
	@discardableResult
	mutating func store(_ url: URL) -> URL? {
		let overwritten = pending
		pending = url
		return overwritten
	}

	/// Consumes and returns the pending URL once, clearing the slot.
	mutating func take() -> URL? {
		let url = pending
		pending = nil
		return url
	}
}

struct RootView: View {
	@ObservedObject var coreContext: CoreContext
	@ObservedObject var telecomManager: TelecomManager
	@ObservedObject var sharedMainViewModel: SharedMainViewModel
	@ObservedObject var navigationManager: NavigationManager
	@State private var pendingURLSlot = PendingURLSlot()
	let appDelegate: AppDelegate

	private func flushPendingURLIfReady() {
		// Preserve upstream timing: do not replay deferred deep links behind WelcomeView.
		guard coreContext.coreIsStarted, !showWelcome, let url = pendingURLSlot.take() else { return }
		Log.info("[RootView] Replaying deferred URL (scheme=\(url.scheme ?? "none"))")
		URIHandler.handleURL(url: url)
	}

	var body: some View {
		Group {
			if coreContext.coreHasStartedOnce {
				if showWelcome {
					ZStack {
						WelcomeView()
						ToastView().zIndex(3)
					}
					.onAppear {
						appDelegate.attach(coreContext: coreContext)
					}
				} else if showAssistant {
					ZStack {
						AssistantView()
						ToastView().zIndex(3)
					}
					.onAppear {
						appDelegate.attach(coreContext: coreContext)
					}
				} else {
					ZStack {
						MainViewSwitcher(
							coreContext: coreContext,
							navigationManager: navigationManager,
							sharedMainViewModel: sharedMainViewModel,
							appDelegate: appDelegate
						)
					}
				}
			} else {
				SplashScreen()
			}
		}
		.onAppear {
			flushPendingURLIfReady()
		}
		.onChange(of: coreContext.coreIsStarted) { started in
			if started {
				flushPendingURLIfReady()
			}
		}
		.onChange(of: sharedMainViewModel.welcomeViewDisplayed) { displayed in
			if displayed {
				flushPendingURLIfReady()
			}
		}
		.onOpenURL { url in
			if SharedMainViewModel.shared.displayedConversation != nil && URIHandler.isSharedExtensionURL(url) {
				SharedMainViewModel.shared.displayedConversation = nil
			}
			if coreContext.coreIsStarted {
				URIHandler.handleURL(url: url)
			} else if let replaced = pendingURLSlot.store(url) {
				Log.warn(
					"[RootView] Overwriting unreplayed deferred URL (previous scheme=\(replaced.scheme ?? "none"), new scheme=\(url.scheme ?? "none"))"
				)
			} else {
				Log.info("[RootView] Deferring URL until core starts (scheme=\(url.scheme ?? "none"))")
			}
		}
		.onContinueUserActivity("INStartCallIntent") { activity in
			guard let interaction = activity.interaction,
				  let intent = interaction.intent as? INStartCallIntent,
				  let person = intent.contacts?.first,
				  let number = person.personHandle?.value else { return }
			
			let isVideo = intent.callCapability == .videoCall
			
			Log.info("[INStartCallIntent] Generic call intent received for number: \(number) isVideo: \(isVideo)")
			
			coreContext.doOnCoreQueue { core in
				if let address = LinphoneUtils.interpretUrl(core: core, url: number) {
					telecomManager.doCallOrJoinConf(address: address, isVideo: isVideo)
				}
			}
		}
	}
	
	
	var showWelcome: Bool {
		!sharedMainViewModel.welcomeViewDisplayed
	}

	var showAssistant: Bool {
		CoreContext.shouldShowAssistant(
			coreIsStarted: coreContext.coreIsStarted,
			accountsEmpty: coreContext.accounts.isEmpty,
			codeScannerIsOpen: coreContext.codeScannerIsOpen,
			assistantProvisioningInProgress: coreContext.assistantProvisioningInProgress,
			displayProfileMode: sharedMainViewModel.displayProfileMode
		)
	}
}

struct MainViewSwitcher: View {
	let coreContext: CoreContext
	let navigationManager: NavigationManager
	let sharedMainViewModel: SharedMainViewModel
	let appDelegate: AppDelegate
	@ObservedObject private var colors = ColorProvider.shared

	var body: some View {
		selectedMainView()
	}
	
	@ViewBuilder
	func selectedMainView() -> some View {
		ContentView()
			.onAppear {
				appDelegate.attach(coreContext: coreContext)
				appDelegate.navigationManager = navigationManager
				
				if let callId = appDelegate.launchNotificationCallId,
				   let peerAddr = appDelegate.launchNotificationPeerAddr,
				   let localAddr = appDelegate.launchNotificationLocalAddr {
					navigationManager.openChatRoom(callId: callId, peerAddr: peerAddr, localAddr: localAddr)
				}
			}
			.id(colors.theme.name)
	}
}
