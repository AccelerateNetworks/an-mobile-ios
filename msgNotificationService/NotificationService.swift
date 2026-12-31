/*
 * Copyright (c) 2010-2020 Belledonne Communications SARL.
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

// swiftlint:disable identifier_name

import UserNotifications
import linphonesw
#if USE_CRASHLYTICS
import Firebase
#endif

var LINPHONE_DUMMY_SUBJECT = "dummy subject"

let appGroupName: String = {
    Bundle.main.object(forInfoDictionaryKey: "APP_GROUP_NAME") as? String
    ?? {
        fatalError("APP_GROUP_NAME not defined in Info.plist")
    }()
}()

extension String {
    func getDisplayNameFromSipAddress(lc: Core) -> String? {
        Log.info("looking for display name for \(self)")
        
        let defaults = UserDefaults.init(suiteName: appGroupName)
        let addressBook = defaults?.dictionary(forKey: "addressBook")
        
        if addressBook == nil {
            Log.info("address book not found in userDefaults")
            return nil
        }
        
        var usePrefix = true
        if let account = lc.defaultAccount, let params = account.params {
            usePrefix = params.useInternationalPrefixForCallsAndChats
        }
        
        if let simpleAddr = lc.interpretUrl(url: self, applyInternationalPrefix: usePrefix) {
            simpleAddr.clean()
            let nomalSipaddr = simpleAddr.asString()
            if let displayName = addressBook?[nomalSipaddr] as? String {
                Log.info("display name for \(self): \(displayName)")
                return displayName
            }
        }
        
        Log.info("display name for \(self) not found in userDefaults")
        return nil
    }
}

struct MsgData: Codable {
    var from: String?
    var body: String?
    var subtitle: String?
    var callId: String?
    var localAddr: String?
    var peerAddr: String?
}

class NotificationService: UNNotificationServiceExtension {
    
    var contentHandler: ((UNNotificationContent) -> Void)?
    // The message path, the stop timer and serviceExtensionTimeWillExpire can race: the handler must run once
    private let handlerLock = NSLock()
    var bestAttemptContent: UNMutableNotificationContent?
    
    var lc: Core?
    /// The user part of the default account, read while the core runs: a group invite title leaves out the own number.
    var ownUsername: String?
    var coreDelegate: CoreDelegate?
    var phoneNoticesDelegate: CoreDelegate?
    var noPresenceDelegate: CoreDelegate?
    /// Second copies of a text the PBX sent twice: deleted before anything shows them (shared with the app)
    lazy var inboundDedupe: InboundMessageDedupe? = InboundMessageDedupe(appGroupId: appGroupName)
    var iterateTimer: DispatchSourceTimer?
    private var mergeDbLockFd: Int32 = -1

    deinit {
        releaseMergeDbLock()
    }

    /// Takes the content handler; only the first caller gets it.
    private func takeContentHandler() -> ((UNNotificationContent) -> Void)? {
        handlerLock.lock()
        defer { handlerLock.unlock() }
        let handler = contentHandler
        contentHandler = nil
        return handler
    }

    /// Delivers the notification content unless it was already delivered.
    private func deliver(_ content: UNNotificationContent) {
        takeContentHandler()?(content)
    }

    private func acquireMergeDbLock() {
        guard mergeDbLockFd < 0,
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupName) else {
            return
        }
        let dir = container.appendingPathComponent("Library/Application Support/linphone", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let lockPath = dir.appendingPathComponent("linphone.db.an-merge.lock").path
        let fd = open(lockPath, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return }
        // Never block the extension's short time budget on the app's merge: try for up to 2 s, then go on without it
        var locked = false
        for _ in 0..<40 {
            if flock(fd, LOCK_SH | LOCK_NB) == 0 { locked = true; break }
            if errno != EWOULDBLOCK && errno != EINTR { break }
            usleep(50_000)
        }
        if locked {
            mergeDbLockFd = fd
        } else {
            Log.warn("[msgNotificationService] merge lock busy, continuing without it")
            close(fd)
        }
    }

    private func releaseMergeDbLock() {
        if mergeDbLockFd >= 0 {
            _ = flock(mergeDbLockFd, LOCK_UN)
            close(mergeDbLockFd)
            mergeDbLockFd = -1
        }
    }

    override init() {
        super.init()
#if USE_CRASHLYTICS
        FirebaseApp.configure()
        Log.installCrashBreadcrumbFlush()
#endif
    }
    
    override func didReceive(_ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        let timeStart = Date.now
        self.contentHandler = contentHandler
        bestAttemptContent = (request.content.mutableCopy() as? UNMutableNotificationContent)
        
        LoggingService.Instance.logLevel = LogLevel.Debug
        Factory.Instance.logCollectionPath = Factory.Instance.getDataDir(context: UnsafeMutablePointer<Int8>(mutating: (appGroupName as NSString).utf8String))
        Factory.Instance.enableLogCollection(state: LogCollectionState.Enabled)
        
        Log.info("[msgNotificationService] start msgNotificationService extension")
        /*
         if (VFSUtil.vfsEnabled(groupName: AppServices.config.appGroupName) && !VFSUtil.activateVFS()) {
         VFSUtil.log("[VFS] Error unable to activate.", .error)
         }
         */
        
        if let bestAttemptContent = bestAttemptContent {
            if let aps = request.content.userInfo["aps"] as? [String: Any], let alert = aps["alert"] as? [String: Any], let locKey = alert["loc-key"] as? String, locKey == "MWI_NOTIFY_STR" {
                bestAttemptContent.title = String(localized: "Voicemail")
                bestAttemptContent.body = String(localized: "New message")
                deliver(bestAttemptContent)
                return
            }
            
			// The push for a copy of a text already deleted as a second copy (by the app or an earlier run of this
			// extension): nothing to show, and no core to start for it
			if let callId = bestAttemptContent.userInfo["call-id"] as? String, inboundDedupe?.verdict(callId: callId) == .dropped {
				Log.info("[msgNotificationService] [\(callId)] brought a second copy of a text, already deleted: nothing to show")
				deliver(UNNotificationContent())
				return
			}

			checkSharedCoreState()
			if !createCore() {
				bestAttemptContent.title = String(localized: "notification_chat_message_received_title")
				deliver(bestAttemptContent)
				return
			}
            if !lc!.config!.getBool(section: "app", key: "disable_chat_feature", defaultValue: false) {
                Log.info("received push payload : \(bestAttemptContent.userInfo.debugDescription)")
                
                if let defaultAccountParams = lc?.defaultAccount?.params, defaultAccountParams.publishEnabled == true {
                    let params = defaultAccountParams
                    let clonedParams = params.clone()
                    clonedParams?.publishEnabled = false
                    lc?.defaultAccount?.params = clonedParams
                }
                
                if let chatRoomInviteAddr = bestAttemptContent.userInfo["chat-room-addr"] as? String, !chatRoomInviteAddr.isEmpty {
                    bestAttemptContent.body = String(localized: "GC_MSG")
                    Log.info("fetch chat room for invite, addr: \(chatRoomInviteAddr)")
                    // Only the subject is kept: the room must be released before the core stops. Released after,
                    // its conference unsubscribes on a stack that is already gone and the extension crashes.
                    let subject: String? = {
                        let chatRoom = lc?.getNewChatRoomFromConfAddr(chatRoomAddr: chatRoomInviteAddr)
                        return chatRoom?.subject
                    }()
                    ownUsername = lc?.defaultAccount?.params?.identityAddress?.username
                    Log.info("chat room invite received from: \(subject ?? "unknown")")
                    // Always show the invite. When the room could not be fetched here (for example the app is
                    // suspended and holds the shared core), tapping the banner opens the app, and the server
                    // sends the invite again once the app registers.
                    if lc?.config?.getBool(section: "app", key: "do_not_disturb", defaultValue: false) == true {
                        bestAttemptContent.sound = nil
                    }
                    stopCore()
                    showGroupInvite(bestAttemptContent, subject: subject)
                    return

                } else if let callId = bestAttemptContent.userInfo["call-id"] as? String {
                    Log.info("fetch msg for callid ["+callId+"]")
                    let message = lc!.getNewMessageFromCallid(callId: callId)
                    PhoneReadNotices.afterDeliveredNotices(core: lc!)
                    
                    if let message = message {
                        
                        // Not searchChatRoom: it ignores the scheme, and sip: and sips: peers are different conversations.
                        if let peerAddr = message.peerAddr
                            , let chatroom = lc!.chatRooms.first(where: { $0.peerAddress?.weakEqual(address2: peerAddr) == true && $0.peerAddress?.secure == peerAddr.secure })
                            , chatroom.muted {
                            Log.info("message comes from a muted chatroom, ignore it")
                            // The message and its room are still held here: the core stops after they are released
                            stopCoreThenDisplay(UNNotificationContent(), notLaterThan: timeStart.addingTimeInterval(25))
                            return
                        }
                        // A second copy of a text (same X-Message-ID, another Call-ID) is deleted by the core that got
                        // it. This core's delegates ran before the message was handed over; the app's core hands it
                        // over before its delegates run, so wait a moment for the app's verdict.
                        let fromAppCore = lc?.globalState != GlobalState.On
                        let verdict = fromAppCore
                            ? inboundDedupe?.waitForVerdict(callId: callId, timeout: 0.3)
                            : inboundDedupe?.verdict(callId: callId)
                        if verdict == .dropped {
                            Log.info("[msgNotificationService] [\(callId)] is a second copy of a text, deleted: nothing to show")
                            stopCoreThenDisplay(UNNotificationContent(), notLaterThan: timeStart.addingTimeInterval(25))
                            return
                        }
                        let msgData = parseMessage(message: message)
                        
                        // Extension only upates app's badge when main shared core is Off = extension's core is On.
                        // Otherwise, the app will update the badge.
                        if lc?.globalState == GlobalState.On, let badge = updateBadge() as NSNumber? {
                            bestAttemptContent.badge = badge
                        }
                        
                        // Do not disturb (#22): the app writes [app] do_not_disturb to the shared config;
                        // while it is on, the message still shows but without a sound.
                        if lc!.config!.getBool(section: "app", key: "do_not_disturb", defaultValue: false) {
                            Log.info("Do not disturb is on, message notification will be silent")
                            bestAttemptContent.sound = nil
                        } else {
                            bestAttemptContent.sound = UNNotificationSound(named: UNNotificationSoundName(rawValue: "msg.caf"))
                        }
                        bestAttemptContent.title = String(localized: "notification_chat_message_received_title")
                        if let subtitle = msgData?.subtitle {
                            bestAttemptContent.subtitle = subtitle
                        }
                        if let body = msgData?.body {
                            bestAttemptContent.body = body
                        }
                        
                        bestAttemptContent.categoryIdentifier = "msg_cat"
                        
                        bestAttemptContent.userInfo.updateValue(msgData?.callId as Any, forKey: "CallId")
                        bestAttemptContent.userInfo.updateValue(msgData?.from as Any, forKey: "from")
                        bestAttemptContent.userInfo.updateValue(msgData?.peerAddr as Any, forKey: "peer_addr")
                        bestAttemptContent.userInfo.updateValue(msgData?.localAddr as Any, forKey: "local_addr")
                        
                        // Do not display any notification if it was a reaction being removed
                        let content: UNNotificationContent =
                            message.reactionContent == " " ? UNNotificationContent() : bestAttemptContent

                        // start remaining time count 25 instead of 30 to make sure we keep at least 5 seconds to stop the core
                        stopCoreThenDisplay(content, notLaterThan: timeStart.addingTimeInterval(25))
                        return
                    } else {
                        Log.info("Message not found for callid ["+callId+"]")
                        stopCore()
                        deliver(UNNotificationContent())
                        return
                    }
                } else {
                    stopCore()
                    deliver(UNNotificationContent())
                    return
                }
            } else {
                stopCore()
                deliver(UNNotificationContent())
                return
            }
        }
    }
    
    /// Before the core is created: 1 with a fresh time means the app's core runs and hands the message over; a stale
    /// 1 is cleared (SharedCoreClaim), and then this extension registers its own core.
    private func checkSharedCoreState() {
        guard let defaults = UserDefaults(suiteName: appGroupName) else { return }
        let now = SharedCoreClaim.clockMs()
        let last = defaults.integer(forKey: SharedCoreClaim.lastUpdateKey)
        let state = defaults.integer(forKey: SharedCoreClaim.stateKey)
        Log.info("[msgNotificationService] shared core state \(state), last update \(last > 0 ? "\(now - last) ms ago" : "never")")
        // A running app refreshes the time every 2 s. Older than that, the app was killed or crashed with its core On:
        // waiting for it would end in "Message not found" after 25 s, so this extension registers its own core.
        if SharedCoreClaim.isStaleMainCore(state: state, lastUpdateMs: last, nowMs: now) {
            defaults.set(SharedCoreClaim.noCoreStarted, forKey: SharedCoreClaim.stateKey)
            Log.warn("[msgNotificationService] the app's core state is stale (no update for \(last > 0 ? "\(now - last) ms" : "ever")): cleared it, starting our own core")
        }
    }

    /// A visible banner for a group invite: the group name when known, otherwise the generic text.
    private func showGroupInvite(_ content: UNMutableNotificationContent, subject: String?) {
        if let subject = subject, !subject.isEmpty {
            content.title = NotificationService.formatSubject(subject, ownUser: ownUsername)
        } else {
            content.title = String(localized: "notification_chat_message_received_title")
        }
        content.body = String(localized: "GC_MSG")
        deliver(content)
    }

    override func serviceExtensionTimeWillExpire() {
        // Called just before the extension will be terminated by the system.
        // Use this as an opportunity to deliver your "best attempt" at modified content, otherwise the original push payload will be used.
        Log.warn("serviceExtensionTimeWillExpire")
        if contentHandler != nil, let bestAttemptContent =  bestAttemptContent {
            NSLog("[msgNotificationService] serviceExtensionTimeWillExpire")
            bestAttemptContent.categoryIdentifier = "app_active"
            if let chatRoomInviteAddr = bestAttemptContent.userInfo["chat-room-addr"] as? String, !chatRoomInviteAddr.isEmpty {
                if lc?.config?.getBool(section: "app", key: "do_not_disturb", defaultValue: false) == true {
                    bestAttemptContent.sound = nil
                }
                stopCore()
                showGroupInvite(bestAttemptContent, subject: nil)
                return
            } else if let callId = bestAttemptContent.userInfo["call-id"] as? String {
                // Do not disturb (#22): read before stopCore(), while the shared config is still loaded.
                if lc?.config?.getBool(section: "app", key: "do_not_disturb", defaultValue: false) == true {
                    bestAttemptContent.sound = nil
                }
                stopCore()
                bestAttemptContent.title = String(localized: "notification_chat_message_received_title")
                bestAttemptContent.body = NSLocalizedString("IM_MSG", comment: "")
                
                deliver(bestAttemptContent)
                return
            } else {
                stopCore()
                deliver(UNNotificationContent())
                return
            }
        }
    }
    
    func parseMessage(message: PushNotificationMessage) -> MsgData? {
        
        var content = ""
        if message.isConferenceInvitationNew {
            content = String(localized: "message_meeting_invitation_notification")
        } else if message.isConferenceInvitationUpdate {
            content =  String(localized: "message_meeting_invitation_updated_notification")
        } else if message.isConferenceInvitationCancellation {
            content =  String(localized: "message_meeting_invitation_cancelled_notification")
        } else {
            content = message.isText ? message.textContent! : "📎 Attachment"
        }
        
        let fromAddr = message.fromAddr?.username
        let callId = message.callId
        let localUri = message.localAddr?.asStringUriOnly()
        let peerUri = message.peerAddr?.asStringUriOnly()
        let reactionContent = message.reactionContent
        let from: String
        if let fromDisplayName = message.fromAddr?.asStringUriOnly().getDisplayNameFromSipAddress(lc: lc!) {
            from = fromDisplayName
        } else {
            from = NotificationService.formatNumber(fromAddr ?? "")
        }
        
        var msgData = MsgData(from: fromAddr, body: "", subtitle: "", callId: callId, localAddr: localUri, peerAddr: peerUri)
        
        if let showMsg = lc!.config?.getBool(section: "ui", key: "display_notification_content", defaultValue: true), showMsg == true {
            msgData.subtitle = message.subject.map {
                NotificationService.formatSubject($0, ownUser: lc?.defaultAccount?.params?.identityAddress?.username)
            } ?? from
            if reactionContent == nil {
                msgData.body = (message.subject != nil ? "\(from): " : "") + content
            } else {
                msgData.body = String(format: String(localized: "notification_chat_message_reaction_received"), from, reactionContent!, content)
            }
        } else {
            if let subject = message.subject {
                msgData.body = subject + ": " + from
            } else {
                msgData.body = from
            }
        }
        
        Log.info("received msg size : \(content.count) \n")
        return msgData
    }
    
	func createCore() -> Bool {
		Log.info("[msgNotificationService] create core")
		acquireMergeDbLock()

		let factoryPath = FileUtil.bundleFilePath("linphonerc-factory")!
		if let config = Config.newForSharedCore(appGroupId: appGroupName, configFilename: "linphonerc", factoryConfigFilename: factoryPath) {
			lc = try? Factory.Instance.createSharedCoreWithConfig(config: config, systemContext: nil, appGroupId: appGroupName, mainCore: false)
			guard let lc else {
				releaseMergeDbLock()
				return false
			}
			// First of the app's delegates: a second copy of a text the PBX sent twice is deleted before the others or
			// the notification see it
			if let inboundDedupe {
				lc.addDelegate(delegate: inboundDedupe.makeCoreDelegate())
			}
			// No delivered notice to a phone number, from this core either (it starts inside getNewMessageFromCallid).
			// None in any group either: this core's Contact has no gr, so the conference server declines the notice
			// room and each wake would leave an empty one. Those stay owed; the app sends them at its next start.
			PhoneReadNotices.recover(core: lc)
			PhoneReadNotices.holdsGroupDeliveredNotices = true
			if let dbPath = PhoneReadNotices.databasePath(appGroupId: appGroupName) {
				let cleared = PhoneReadNotices.clearOwed(dbPath: dbPath)
				if cleared > 0 { Log.info("[msgNotificationService] cleared \(cleared) notice(s) owed to phone numbers") }
			}
			// off from before the start: the start resends every owed delivered notice, groups included
			PhoneReadNotices.holdDeliveredNotices(core: lc)
			let phoneNotices = CoreDelegateStub(onMessageReceived: { (core: Core, room: ChatRoom, message: ChatMessage) in
				PhoneReadNotices.beforeDeliveredNotice(core: core, room: room, messages: [message])
				PhoneReadNotices.watchDownload(core: core, room: room, message: message)
			}, onMessagesReceived: { (core: Core, room: ChatRoom, messages: [ChatMessage]) in
				PhoneReadNotices.beforeDeliveredNotice(core: core, room: room, messages: messages)
				messages.forEach { PhoneReadNotices.watchDownload(core: core, room: room, message: $0) }
			})
			phoneNoticesDelegate = phoneNotices
			lc.addDelegate(delegate: phoneNotices)
			// Never any presence subscription from here: the shared config can hold the SDK's switch on ([net]
			// friendlist_subscription_enabled, written by older app versions), and then each wake subscribed every
			// flagged friend once registered and left the dialogs open on the PBX when it stopped. The lists are turned
			// off in memory only, as they load (Startup) and before the account registers (Configuring, On); the config
			// is not touched, since the app reads the SDK's switch as the user's presence choice.
			let noPresence = CoreDelegateStub(onGlobalStateChanged: { (core: Core, state: GlobalState, _: String) in
				if state == .Configuring || state == .On {
					NotificationService.turnOffPresence(core.friendsLists)
				}
			}, onFriendListCreated: { (_: Core, list: FriendList) in
				NotificationService.turnOffPresence([list])
			})
			noPresenceDelegate = noPresence
			lc.addDelegate(delegate: noPresence)
			return true
		} else {
			releaseMergeDbLock()
			return false
		}
	}
    
    /// Turns the lists' presence subscriptions off for this core only (nothing is written to the config or DB)
    static func turnOffPresence(_ lists: [FriendList]) {
        for list in lists where list.subscriptionsEnabled {
            list.subscriptionsEnabled = false
            Log.info("[msgNotificationService] presence off for friend list [\(list.displayName ?? "")]")
        }
    }

    func stopCore() {
        Log.info("stop core")
        if let lc = lc {
            PhoneReadNotices.afterDeliveredNotices(core: lc)
            PhoneReadNotices.afterDisplayedNotice(core: lc)
            lc.stop()
        }
        releaseMergeDbLock()
    }

    // Stops the core and displays the notification as soon as it reaches Off, so that pending IMDNs are sent
    // first: the core stays in Shutdown while they are in flight. If running on flexisip 2.4 or older, will
    // wait for timeout configured by config variable 'misc' > 'delay_message_send_app_ext_s'.
    //
    // Waiting for Off can never be open ended. linphone_core_stop_async() is meant to force the shutdown after
    // misc/max_stop_async_time, but that safety net is armed by sal_begin_background_task(), which returns 0 in
    // an app extension: the core then stays in Shutdown for as long as the server keeps talking to it, which a
    // stream of conference NOTIFYs does indefinitely. So we bound the wait on the delay the IMDNs actually need
    // and force the stop past it. The core must always end up Off: that is what releases the shared core for
    // the next pushes.
    func stopCoreThenDisplay(_ content: UNNotificationContent, notLaterThan hardDeadline: Date) {
        guard let lc = lc, lc.globalState == GlobalState.On else {
            // Already stopped, typically by a main core starting up: nothing left to wait for.
            display(content)
            return
        }

        let imdnDelay = lc.config?.getInt(section: "misc", key: "delay_message_send_app_ext_s", defaultValue: 3) ?? 3
        let deadline = min(Date.now.addingTimeInterval(TimeInterval(imdnDelay) + 1), hardDeadline)

        coreDelegate = CoreDelegateStub(onGlobalStateChanged: { [weak self] (_: Core, gstate: GlobalState, _: String) in
            // Called from within linphone_core_iterate(), where stopping the core is forbidden. It is off anyway.
            if gstate == .Off {
                self?.display(content, coreIsOff: true)
            }
        })
        lc.addDelegate(delegate: coreDelegate!)
        PhoneReadNotices.afterDeliveredNotices(core: lc)
        PhoneReadNotices.afterDisplayedNotice(core: lc)
        lc.stopAsync()

        // Auto iterate does not work for app extension, so we manualy loop.
        // This is what sends the IMDNs and ends the shutdown
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(20))
        timer.setEventHandler { [weak self] in
            guard let self = self, self.contentHandler != nil else { return }
            self.lc?.iterate()
            if Date.now >= deadline {
                Log.warn("core did not stop by itself, forcing it")
                self.display(content)
            }
        }
        iterateTimer = timer
        timer.resume()
    }

    // Single exit point of the message path: stops the core, then displays. Only the first call counts.
    func display(_ content: UNNotificationContent, coreIsOff: Bool = false) {
        guard let contentHandler = takeContentHandler() else { return }
        iterateTimer?.cancel()
        iterateTimer = nil
        if !coreIsOff {
            stopCore()
        } else {
            releaseMergeDbLock()
        }
        contentHandler(content)
    }

    func updateBadge() -> Int {
        var count = 0
        count += lc!.unreadChatMessageCount
        count += lc!.missedCallsCount
        count += lc!.callsNb
        Log.info("badge: \(count)\n")
        
        return count
    }
    
}

// swiftlint:enable identifier_name

extension NotificationService {
    /// A group subject as the app's conversation list shows it (GroupTitle): "sips:12067155700@host" -> "(206) 715-5700",
    /// "+1 206-209-8768, +1 206-739-3026" -> "(206) 209-8768, (206) 739-3026" without the user's own number,
    /// "Name <sip:101@host>" -> "101". A subject that is neither numbers nor addresses ("Family") is kept as it is.
    static func formatSubject(_ subject: String, ownUser: String?) -> String {
        var parts: [(text: String, wasAddress: Bool)] = []
        for chunk in subject.components(separatedBy: ",") {
            let text = chunk.trimmingCharacters(in: .whitespacesAndNewlines)
            if let user = userOfAddress(text) {
                parts.append((user, true))
            } else {
                for piece in text.components(separatedBy: ";") {
                    let trimmed = piece.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { parts.append((trimmed, false)) }
                }
            }
        }
        guard !parts.isEmpty else { return subject }
        let anyAddress = parts.contains { $0.wasAddress }
        let allNumbers = parts.allSatisfy { numberDisplay($0.text) != nil }
        guard anyAddress || allNumbers else { return subject }
        let formatted = parts.map { formatNumber($0.text) }
        let own = ownUser.map { formatNumber($0) }
        var shown: [String] = []
        for name in formatted where !shown.contains(name) && name != own {
            shown.append(name)
        }
        if shown.isEmpty, let first = formatted.first { shown = [first] }
        return shown.joined(separator: ", ")
    }

    /// "sips:12067155700@host;gr=x" or "Name <sip:101@host>" -> "12067155700" or "101"; nil when it is not one address.
    static func userOfAddress(_ text: String) -> String? {
        var uri = Substring(text)
        if let open = uri.lastIndex(of: "<"), uri.hasSuffix(">") {
            uri = uri[uri.index(after: open)..<uri.index(before: uri.endIndex)]
        }
        let lower = uri.lowercased()
        guard lower.hasPrefix("sip:") || lower.hasPrefix("sips:"), let colon = uri.firstIndex(of: ":") else { return nil }
        let rest = uri[uri.index(after: colon)...]
        guard let at = rest.firstIndex(of: "@") else { return nil }
        let user = rest[..<at].split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        let decoded = String(user).removingPercentEncoding ?? String(user)
        return decoded.isEmpty ? nil : decoded
    }

    /// "+12068180879" or "2068180879" -> "(206) 818-0879", as the app shows numbers; anything else unchanged.
    /// (The app's PhoneNumberDisplayFormatter is not part of this extension's target.)
    static func formatNumber(_ raw: String) -> String {
        numberDisplay(raw) ?? raw
    }

    /// "(206) 818-0879" for a North American number, nil for anything else.
    static func numberDisplay(_ raw: String) -> String? {
        let digits = raw.filter { $0.isNumber }
        let national: String
        if digits.count == 11 && digits.hasPrefix("1") {
            national = String(digits.dropFirst())
        } else if digits.count == 10 {
            national = digits
        } else {
            return nil
        }
        let chars = Array(national)
        guard raw.allSatisfy({ $0.isNumber || "+-() .".contains($0) }),
              let npa = chars[0].wholeNumberValue, npa >= 2,
              let nxx = chars[3].wholeNumberValue, nxx >= 2 else {
            return nil
        }
        return "(\(String(chars[0...2]))) \(String(chars[3...5]))-\(String(chars[6...9]))"
    }
}
