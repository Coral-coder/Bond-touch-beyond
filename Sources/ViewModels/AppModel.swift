import CloudKit
import Combine
import CoreLocation
import Foundation
import UserNotifications
import StoreKit
import SwiftUI
import UIKit

/// The user's own heartbeat on its way to a partner (see `AppModel.sendHeartbeat`).
struct HeartbeatSend: Equatable {
    var bondID: String
    var bpm: Int
    /// The send went through: from then the partner's bracelet beats for 5 s.
    var delivered = false
}

/// Ties the iCloud relay, the bracelet, HealthKit, and local storage together, and owns
/// the app state the views render. Supports multiple partners.
@MainActor
final class AppModel: ObservableObject {
    /// Partners bonded over iCloud (CloudKit shared zones).
    @Published var cloudPartners: [Partner] = [] {
        didSet { BondKeeper.remember(cloudPartners) }
    }
    /// Contact with each partner as this phone saw it (nudges, streaks, balance).
    @Published var contactLogs: [String: ContactLog] = ContactLogStore.load()
    /// Partners whose bond iCloud couldn't find for days, kept 30 days to restore.
    @Published var removedBonds: [RemovedBond] = BondKeeper.removed()
    /// iCloud invites the user created that no partner has accepted yet.
    @Published var cloudPending: [Bond] = []

    // Original Bond Touch backend (runs in parallel with iCloud; see AppModel+Legacy).
    @Published var legacyPartners: [Partner] = []
    @Published var legacyPending: [Bond] = []
    /// Bond invites other original-app users sent to this account (accept / decline).
    @Published var incomingInvites: [Bond] = []
    /// Touch Language per original-app bond, as stored on the server.
    @Published var legacyMeanings: [String: [TouchMeaning]] = [:]
    @Published var legacyStatus = "Not signed in"
    @Published var legacyLastSync: Date?
    var legacyTask: Task<Void, Never>?
    /// Polls iCloud bonds every few seconds while the app is foregrounded, so a live
    /// back-and-forth updates without waiting on a silent push (iOS throttles those heavily
    /// in the foreground). Cancelled when the app leaves the foreground — pushes cover that.
    var cloudPollTask: Task<Void, Never>?
    var legacyProfileTask: Task<Void, Never>?
    var legacyPrimed = false
    var legacyCycle = 0
    var legacyLastLocationPush = Date.distantPast

    // Encrypted chat with original-app partners (see AppModel+Chat).
    let chat = BondChat()
    /// Partner Firebase UID + legacy phone number per bond, for their key files and photos.
    var legacyPartnerAccounts: [String: (uid: String, phone: String)] = [:]
    var chatSessionAttempts: [String: Date] = [:]
    /// Partner icon from the bond's settings (kept when updating the colour).
    var legacyPartnerIcons: [String: String] = [:]
    var chatMaintenanceDone = false
    @Published var legacyChatStatus = ""

    // Profile photos (see AppModel+Photos).
    @Published var partnerPhotos: [String: UIImage] = [:]
    @Published var myPhoto: UIImage?
    var photoRequests: Set<String> = []
    /// This device's APNs token (set once iOS registers it), published to partners so they can
    /// wake this phone directly. Each partner's token, by bond, for the same in reverse.
    var myPushToken = ""
    var partnerPushTokens: [String: String] = [:]
    /// Cloud bonds this device has already pushed its profile (incl. photo) to this session.
    var profileSyncedBondIDs: Set<String> = []
    /// The Apple Watch link (touch bar + meanings on the watch).
    let watch = WatchBridge()
    /// The home-screen widget's snapshot updates (see AppModel+Widget).
    var widgetWatch = Set<AnyCancellable>()
    /// The partner photo last written for the widget: "bond#image" → thumbnail file.
    var widgetPhotoData: [String: Data] = [:]
    /// Repairs a bracelet stuck in firmware-update mode.
    let recovery = FirmwareRecovery()
    /// Keeps the app running in the background for original-app partners.
    let keeper = BackgroundKeeper()

    /// Every partner, once each: iCloud partners, plus original-app partners who aren't on
    /// iCloud with you yet. A partner who has moved to iCloud is shown (and synced) only
    /// through their iCloud bond.
    var partners: [Partner] {
        let migrated = migratedLegacyIDs
        let all = cloudPartners + legacyPartners.filter { !migrated.contains($0.id) }
        // In the user's order; anyone not placed yet keeps their place after those who are.
        let order = store.partnerOrder
        return all.enumerated().sorted { a, b in
            let ia = order.firstIndex(of: a.element.id) ?? order.count + a.offset
            let ib = order.firstIndex(of: b.element.id) ?? order.count + b.offset
            return ia < ib
        }.map(\.element)
    }

    /// Saves a new partner order (from the Reorder screen).
    func reorderPartners(_ ids: [String]) {
        objectWillChange.send()
        store.partnerOrder = ids
    }
    /// Every invite the user sent that has not been accepted yet.
    var pendingBonds: [Bond] { cloudPending + legacyPending }
    @Published var selectedPartnerID: String?
    @Published var history: [TouchMessage] = []                  // sent + received touches
    private var historyIDs: Set<UUID> = []
    private var missedPending: Set<UUID> = []
    /// Per iCloud bond: how far the partner's phone has received our chat messages.
    @Published var partnerSeenMessage: [String: Int] = [:]

    /// Adds touches to the feed, skipping ones already present (the backends re-fetch on
    /// each launch), sorting by time, and saving to disk so the feed survives app updates.
    func recordTouches(_ touches: [TouchMessage]) {
        // Started while the iPhone was locked, and it's unlocked by now: the saved feed is read
        // first, so these are added to it and saved with it (see `loadArchivesIfNeeded`).
        loadArchivesIfNeeded()
        var added = false
        for var t in touches where !historyIDs.contains(t.id) {
            if missedPending.remove(t.id) != nil { t.missed = true }
            history.append(t)
            historyIDs.insert(t.id)
            added = true
            noteContact(bondID: t.bondID, mine: isMine(t), at: t.sentAt)
        }
        guard added else { return }
        history = TouchArchive.recent(history)   // 3 days
        history.sort { $0.sentAt < $1.sentAt }
        TouchArchive.save(history)
    }

    func recordTouch(_ touch: TouchMessage) { recordTouches([touch]) }
    @Published var messagesByBond: [String: [ChatMessage]] = [:] // chat per bond
    @Published var statusLine: String = "Starting…"
    /// The invite link for a bond just created (share or copy it to the partner).
    @Published var pendingInviteURL: URL?
    @Published var braceletState: BraceletState = .disconnected
    @Published var partnerHeartbeatActive = false
    /// True while the user's own heartbeat is on its way and, once it has gone through, for the
    /// 5 s it beats on the partner's bracelet.
    @Published var sendingHeartbeat = false
    /// That heartbeat: who it's for, its BPM, and whether the send has gone through (only
    /// then is the partner's bracelet beating).
    @Published var heartbeatSend: HeartbeatSend?
    /// Counts heartbeat sends, so the end of one never clears the state of a newer one.
    private var heartbeatSendCount = 0
    @Published private(set) var myUserID: String = ""
    @Published private(set) var ready = false
    /// nil when iCloud is usable; otherwise why it isn't, shown to the user. iCloud features
    /// (pairing, photos, heartbeat relay) need this to be nil; the original backend doesn't.
    @Published var iCloudStatus: String?

    /// Re-checks iCloud and, if it became available, finishes the iCloud setup bootstrap did
    /// not. Call when the app returns to the foreground (the user may have just signed in).
    func refreshICloudStatus() async {
        let msg = await relay.accountStatusMessage()
        iCloudStatus = msg
        if msg == nil, !ready { await bootstrap() }
    }

    let bracelet = BraceletManager()
    /// Vibrates the phone like the bracelet would, when the bracelet isn't connected.
    let haptics = PhoneHaptics.shared

    /// Plays a partner's touch on the bracelet — or, if the bracelet isn't connected (or the
    /// touch doesn't reach it), on the phone's vibration motor in the same rhythm. In the
    /// background the phone can't run its own vibration, so the touch is held for the
    /// bracelet and the push notification is what buzzes.
    func feel(_ touch: TouchMessage) {
        // totwoo jewellery lights in the touch's colour, whatever else plays it.
        totwoo.play(touch)
        // Sent from Matrix mode: the screen goes Matrix while it plays (arriving or replayed).
        if touch.isMatrix { showMatrix(for: touch) }
        if let bpm = touch.heartbeatBPM { feelHeartbeat(touch, bpm: bpm); return }
        let foreground = UIApplication.shared.applicationState == .active
        if bracelet.play(touch, holdIfOffline: !foreground) { return }
        if foreground {
            haptics.play(touch)
            NetLog.shared.log(.recv, "Bracelet not connected — played the touch on the phone")
        }
        // In the background the notification is the fallback: the chime once, one vibration.
    }

    /// A heartbeat on screen now (the live EKG card), and its monitor beep.
    @Published var heartbeatShow: HeartbeatShow?
    /// A partner's kiss on screen now (it arrived with the app open).
    @Published var kissShow: KissShow?
    /// A touch sent from Matrix mode playing now: the screen goes Matrix until it's done.
    @Published var matrixShow: MatrixShow?
    /// Kisses from partners, newest first (for CarPlay and the kiss card), kept on this phone.
    @Published var receivedKisses: [KissEvent] = KissEvent.load()
    /// A tapped notification's destination, until the screens have opened it.
    @Published var route: AppRoute?
    /// The Apple Watch's Stand-in mode is on: it plays every touch itself, like the bracelet.
    @Published var watchStandIn = false {
        didSet { if watchStandIn != oldValue { Task { await publishPresence(force: true) } } }
    }
    /// Counts double taps on the user's bracelet (Private Space unlocks on one).
    @Published var braceletDoubleTaps = 0

    /// Plays a heartbeat: on a Bond Touch More the band glows between beats and each beat is
    /// a spike up and down the bar (the only part that vibrates); on other bracelets a pulse
    /// per beat. With the app open the phone beats it too, in haptics only (no sound), while
    /// a live EKG draws it like a heart monitor — on the card and in its own panel.
    func feelHeartbeat(_ touch: TouchMessage, bpm: Int) {
        let foreground = UIApplication.shared.applicationState == .active
        let seconds = 5.0
        if bracelet.isReady {
            // One message: the bracelet plays all the beats itself, in time.
            bracelet.playHeartbeat(bpm: bpm, seconds: seconds, colorRGB: touch.colorRGB, bondID: touch.bondID)
        }
        if foreground { haptics.playHeartbeat(bpm: bpm, seconds: seconds) }
        guard foreground else { return }
        let mine = touch.senderID == myUserID || touch.senderID == ChatMessage.legacySelf
        let name = mine ? "Your" : (partners.first { $0.id == touch.bondID }?.displayName ?? "Partner")
        let show = HeartbeatShow(bpm: bpm, colorRGB: touch.colorRGB, name: mine ? "Your" : name,
                                 start: Date(), seconds: seconds, touchID: touch.id)
        heartbeatShow = show
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64((seconds + 0.6) * 1_000_000_000))
            if self.heartbeatShow?.id == show.id { self.heartbeatShow = nil }
        }
    }

    /// A partner's pulse: their latest heart rate from Health, or the last heartbeat they sent,
    /// whichever is newer, with when it was taken.
    func partnerPulse(_ bondID: String) -> (bpm: Int, at: Date)? {
        var best: (bpm: Int, at: Date)?
        if let hr = partners.first(where: { $0.id == bondID })?.presence?.mood?.heartRate?.last, hr.count == 2, hr[1] > 0 {
            best = (Int(hr[1].rounded()), Date(timeIntervalSince1970: hr[0]))
        }
        if let beat = history.last(where: { $0.bondID == bondID && $0.heartbeatBPM != nil && !isMine($0) }),
           let bpm = beat.heartbeatBPM, beat.sentAt > (best?.at ?? .distantPast) {
            best = (bpm, beat.sentAt)
        }
        return best
    }

    /// Feel a partner's pulse now: it beats on the bracelet, the phone and the watch, with the
    /// live EKG on screen. Only here; nothing is sent to them.
    func feelPulse(_ bondID: String) {
        guard let pulse = partnerPulse(bondID) else { return }
        let touch = heartbeatTouch(bpm: pulse.bpm, bondID: bondID, senderID: "pulse-\(bondID)")
        feelHeartbeat(touch, bpm: pulse.bpm)
        watch.play(touch)
    }

    func dismissHeartbeat() {
        heartbeatShow = nil
    }

    /// When the heartbeat `touch` started playing, while it's playing (its EKG draws live).
    func heartbeatStart(for touch: TouchMessage) -> Date? {
        heartbeatShow?.touchID == touch.id ? heartbeatShow?.start : nil
    }

    /// A heartbeat as a touch: the EKG on the Bond Touch More bar, tagged with its BPM.
    func heartbeatTouch(bpm: Int, bondID: String, senderID: String, id: UUID = UUID(), sentAt: Date = Date()) -> TouchMessage {
        TouchMessage(id: id, bondID: bondID, senderID: senderID, pattern: EKG.samples(bpm: bpm),
                     generation: 3, colorRGB: EKG.colorRGB, sentAt: sentAt, heartbeatBPM: bpm)
    }
    let store = LocalStore()
    let heart = HeartRateService()
    /// The partner whose chat is on screen right now (nil when no chat is open), so that
    /// chat's notifications don't show while you're reading it.
    var viewingChatBondID: String?
    /// Bond Heart: the pendant and the heartbeat library (AppModel+BondHeart).
    let pendant = HeartPendant()
    /// totwoo jewellery, worn instead of (or as well as) a Bond Touch bracelet.
    let totwoo = TotwooBracelet()
    let heartLibrary = HeartLibrary()
    let location = LocationService()
    let relay = CloudRelay()
    /// The shared Us space (dates, likes, to-dos, notes, whiteboard, chess) per partner.
    let together = TogetherStore()
    /// The weather here, shared with partners in the status snapshot (Settings can turn it off).
    @Published var myWeather: WeatherInfo?
    /// Your personal battery (Health + your mood logs), shared quietly with partners.
    let battery = BatteryService()
    var lastBatteryRead = Date.distantPast
    var lastCareAlert = Date.distantPast
    /// The weather where each partner is, looked up here from the location they share.
    @Published var partnerWeather: [String: WeatherInfo] = [:]

    /// Location sharing — on unless the user turned it off. Kept in the Keychain, so it stays
    /// as set across updates and reinstalls.
    @Published var sharingLocation = StickySetting.bool("shareLocation", default: true)

    var selectedPartner: Partner? { partners.first { $0.id == selectedPartnerID } }
    var activeBond: Bond? { selectedPartner?.bond }

    init() {
        // Started while the iPhone is locked (a push, the bracelet, a location event): the feed
        // and chat files can't be read yet. They're read once it's unlocked and merged with
        // what arrived meanwhile (`loadArchivesIfNeeded`); until then nothing is saved over them.
        archivesLoaded = UIApplication.shared.isProtectedDataAvailable
        TouchArchive.loaded = archivesLoaded
        ChatArchive.loaded = archivesLoaded
        messagesByBond = ChatArchive.load()
        // A send cut short by the app closing didn't finish.
        history = TouchArchive.load().map { var t = $0; if t.delivery == .sending { t.delivery = .failed }; return t }
        historyIDs = Set(history.map { $0.id })
        NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)
            .sink { [weak self] _ in Task { @MainActor in self?.protectedDataBecameAvailable() } }
            .store(in: &statusWatch)
        bracelet.$state.receive(on: DispatchQueue.main).assign(to: &$braceletState)
        bracelet.$heartbeatActive.receive(on: DispatchQueue.main).assign(to: &$partnerHeartbeatActive)
        location.onUpdate = { [weak self] fix in Task { @MainActor in await self?.broadcastLocation(fix) } }
        location.onArrive = { [weak self] id in Task { @MainActor in await self?.arrived(at: id) } }
        store.$savedPlaces
            .sink { [weak self] places in Task { @MainActor in self?.location.monitor(places) } }
            .store(in: &statusWatch)
        // A touch made on the user's own bracelet: on a Bond Touch More it's for the partner
        // in the slot it was made in; otherwise for the selected partner.
        bracelet.onLocalTap = { [weak self] pattern, generation, slotBondID in
            Task { @MainActor in
                guard let self else { return }
                // iOS can relaunch the app in the background for this very touch: the partners
                // aren't loaded until start-up has run, so wait for one under way (never start one).
                if let starting = self.bootstrapTask { await starting.value }
                let target = slotBondID.flatMap { id in self.partners.contains { $0.id == id } ? id : nil }
                await self.sendTouch(pattern: pattern, generation: generation,
                                     colorRGB: self.store.profile.colorRGB, toBondID: target)
            }
        }
        // A tap on totwoo jewellery: a touch for the selected partner, in your colour.
        totwoo.onTap = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                _ = await self.sendTouch(pattern: [300], generation: 2, colorRGB: self.store.profile.colorRGB,
                                         matchMeaning: false)
            }
        }
        // The bracelet's partner slots follow the partner list: one slot per partner (up to
        // three), lit in that partner's colour — what the original app sends after pairing.
        Publishers.CombineLatest3($cloudPartners, $legacyPartners, store.$partnerOrder)
            .debounce(for: .milliseconds(300), scheduler: DispatchQueue.main)
            .sink { [weak self] _, _, _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.bracelet.setPartnerMenu(self.partners.map { (id: $0.id, rgb: $0.colorRGB) })
                    Poly.notePartnerCount(self.partners.count)
                }
            }
            .store(in: &statusWatch)
        watchStatusForPresence()
        // A touch that didn't make it to the bracelet plays on the phone instead.
        bracelet.onPlayFailed = { [weak self] touch in
            Task { @MainActor in
                if let bpm = touch.heartbeatBPM { self?.haptics.playHeartbeat(bpm: bpm) } else { self?.haptics.play(touch) }
            }
        }
        // A double tap on the bracelet is an action, not a touch: it unlocks Private Space.
        bracelet.onDoubleTap = { [weak self] in
            Task { @MainActor in
                self?.braceletDoubleTaps += 1
                NetLog.shared.log(.recv, "Bracelet double-tapped")
            }
        }
        // Choosing a partner on the bracelet selects them in the app (slot n = n-th partner,
        // as the partner menu is laid out), and choosing in the app tells the bracelet.
        bracelet.onSlotSelected = { [weak self] slot in
            Task { @MainActor in
                guard let self, self.partners.indices.contains(slot - 1) else { return }
                self.selectedPartnerID = self.partners[slot - 1].id
            }
        }
        $selectedPartnerID.removeDuplicates()
            .sink { [weak self] id in
                Task { @MainActor in
                    guard let self, let id, let i = self.partners.firstIndex(where: { $0.id == id }) else { return }
                    self.bracelet.selectPartnerSlot(i + 1)
                }
            }
            .store(in: &statusWatch)
        // Low bracelet battery: one phone notification per discharge, as the original.
        bracelet.$batteryPercent.combineLatest(bracelet.$charging)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] pct, charging in
                Task { @MainActor in self?.checkBraceletBattery(pct, charging: charging == true) }
            }
            .store(in: &statusWatch)
        // The watch stands in for the bracelet: woken once when a connected bracelet has been
        // gone 20 s, stopped when it's back.
        bracelet.$state.removeDuplicates()
            .debounce(for: .seconds(20), scheduler: DispatchQueue.main)
            .sink { [weak self] state in Task { @MainActor in self?.updateWatchStandIn(state: state) } }
            .store(in: &statusWatch)
        // The notification extension decrypts partners' touch pushes with the bond codes.
        store.$cloudBondCodes
            .sink { codes in SharedBonds.save(Array(codes.keys)) }
            .store(in: &statusWatch)
        // The bracelet shows the user's own colour (sent at every pairing).
        bracelet.setUserColor(store.profile.colorRGB)
        watch.start(self)
        startWidgetSync()
        recovery.start(bracelet)
        AppModel.shared = self
    }

    // MARK: - History files while the iPhone is locked

    /// False while the saved feed and chats haven't been read: the app was started with the
    /// iPhone locked, when their files (complete protection, by design) can't be opened.
    private var archivesLoaded = true

    /// Reads the saved feed and chats once the iPhone is unlocked, if that couldn't be done at
    /// start, merges them with what arrived in memory meanwhile, and saves. Until then nothing
    /// is written to either file (`TouchArchive.loaded`, `ChatArchive.loaded`), so a near-empty
    /// state never replaces the real history.
    private func loadArchivesIfNeeded() {
        guard !archivesLoaded, UIApplication.shared.isProtectedDataAvailable else { return }
        // Touches: the saved ones as they were (a send cut short by the app closing didn't
        // finish), then the ones that arrived meanwhile and aren't among them.
        let saved = TouchArchive.load().map { (touch: TouchMessage) -> TouchMessage in
            var t = touch
            if t.delivery == .sending { t.delivery = .failed }
            return t
        }
        let savedIDs = Set(saved.map { $0.id })
        var touches = TouchArchive.recent(saved + history.filter { !savedIDs.contains($0.id) })
        touches.sort { $0.sentAt < $1.sentAt }
        history = touches
        historyIDs.formUnion(savedIDs)
        // Chats: the same, per bond.
        var chats = ChatArchive.load()
        for (bondID, list) in messagesByBond {
            let known = Set((chats[bondID] ?? []).map { $0.id })
            let fresh = list.filter { !known.contains($0.id) }
            guard !fresh.isEmpty else { continue }
            var all = (chats[bondID] ?? []) + fresh
            all.sort { $0.sentAt < $1.sentAt }
            chats[bondID] = all
        }
        messagesByBond = chats
        archivesLoaded = true
        TouchArchive.loaded = true
        ChatArchive.loaded = true
        TouchArchive.save(history)
        ChatArchive.save(messagesByBond)
        NetLog.shared.log(.ok, "iPhone unlocked — history read and merged")
    }

    /// The iPhone was unlocked. A save made while it was locked didn't reach the files
    /// (nothing was lost in memory), so both are saved now — after reading them first, if
    /// the app was started while it was locked.
    private func protectedDataBecameAvailable() {
        guard archivesLoaded else { loadArchivesIfNeeded(); return }
        guard UIApplication.shared.isProtectedDataAvailable else { return }
        TouchArchive.save(history)
        ChatArchive.save(messagesByBond)
    }

    private var batteryAlerted = UserDefaults.standard.bool(forKey: "BondBatteryAlerted") {
        didSet { UserDefaults.standard.set(batteryAlerted, forKey: "BondBatteryAlerted") }
    }

    /// Notifies once when the bracelet runs low (its own low-battery level when it reports
    /// one, else 15 %); re-armed once it's charging or back above 30 %.
    private func checkBraceletBattery(_ pct: Int?, charging: Bool) {
        guard let pct else { return }
        if charging || pct >= 30 { batteryAlerted = false; return }
        let low = bracelet.batteryAlert?.lowPercent ?? 15
        guard pct <= low, !batteryAlerted else { return }
        batteryAlerted = true
        guard NotificationKind.bracelet.isOn else { return }
        let content = UNMutableNotificationContent()
        content.title = "Bracelet battery low"
        content.body = "Your bracelet is at \(pct)%. Charge it soon so you don't miss any touches."
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "bracelet-battery", content: content, trigger: nil))
        NetLog.shared.log(.fail, "Bracelet battery low", "\(pct)%")
    }

    /// A weak reference so the scene delegate can route an accepted CloudKit share invite in.
    static weak var shared: AppModel?

    /// Whether the app keeps running in the background: on in Settings and there's a partner.
    /// iCloud partners also wake the app with pushes, but iOS throttles those (and drops them
    /// once the app is swiped away), so a touch could sit unplayed until the app was opened.
    /// Kept running, the app keeps checking iCloud and plays every touch on the bracelet.
    var needsBackgroundKeepAlive: Bool {
        guard store.keepAliveInBackground else { return false }
        return !cloudPartners.isEmpty || (legacySignedIn && hasOriginalOnlyPartners)
    }

    func updateKeepAlive() {
        if needsBackgroundKeepAlive { keeper.start() } else { keeper.stop() }
    }

    /// True while the app is in the background (kept running for the bracelet).
    var inBackground: Bool { UIApplication.shared.applicationState == .background }

    // MARK: - Presence (live location)

    func setLocationSharing(_ on: Bool) {
        sharingLocation = on
        StickySetting.set("shareLocation", on)
        Task { await legacySetSharing(on) }
        if on {
            location.start()
        } else {
            location.stop()
            Task { await setOnline(true) }   // keep presence, drop the shared coordinates
        }
    }

    // MARK: - Fresh status on demand (Find My style)

    /// When each partner was last asked for a fresh status.
    private static var refreshAsked: [String: Date] = [:]

    /// Wakes partners whose status is over a minute old: a silent push makes their phone
    /// publish its full status straight away — online, mood and HRV, battery, and a fresh
    /// location fix if they share it (`answerRefresh`). Sent when the app comes to the front
    /// or the map opens, at most every 2 minutes per partner. iOS may delay or drop silent
    /// pushes; the partner's own background updates cover the rest.
    func requestPartnerLocations() {
        for partner in cloudPartners {
            guard let token = partnerPushTokens[partner.id], !token.isEmpty,
                  Date().timeIntervalSince(partner.presence?.sentAt ?? .distantPast) > 60,
                  Date().timeIntervalSince(Self.refreshAsked[partner.id] ?? .distantPast) > 120 else { continue }
            Self.refreshAsked[partner.id] = Date()
            let locator = BondCrypto.locator(forCode: partner.id)
            Task { await APNsClient.shared.sendBackground(toDeviceToken: token, extra: ["bl": locator, "g": "loc"]) }
        }
    }

    /// A partner opened the app: publish everything fresh (with a new fix when sharing).
    private func answerRefresh(_ userInfo: [AnyHashable: Any]) async -> Bool {
        guard userInfo["g"] as? String == "loc" else { return false }
        guard let locator = userInfo["bl"] as? String,
              cloudPartners.contains(where: { BondCrypto.locator(forCode: $0.id) == locator }) else { return true }
        if sharingLocation { _ = await location.freshFix() }
        await publishPresence(force: true)
        await refreshAll()   // and pick up anything they sent
        return true
    }

    private func broadcastLocation(_ fix: CLLocation) async {
        checkMeetings()
        guard sharingLocation else { return }
        await legacyPushLocation(fix.coordinate)
        await publishPresence(force: false)   // throttled — fixes can arrive every few seconds
    }

    // MARK: - Kiss

    /// Sends a kiss to the selected partner (or `toBondID`): their phone and watch play the kiss
    /// sound and say "{name} kissed you! 💋", with Kiss back and Send a touch right there. No
    /// touch, nothing on the bracelet. Sent from Matrix mode, it arrives in Matrix mode.
    @discardableResult
    func sendKiss(toBondID: String? = nil) async -> Bool {
        // To a given partner without selecting them: the screens stay on the partner they show.
        guard let bond = bond(for: toBondID) else { statusLine = "Choose a partner first."; return false }
        guard !bond.legacy else { statusLine = "Kisses go to partners on iCloud."; return false }
        guard partnerPushTokens[bond.id]?.isEmpty == false else {
            statusLine = "Can't reach \(bond.partnerName)'s phone yet."; return false
        }
        let me = store.profile.name.isEmpty ? "Someone" : store.profile.name
        await pushPartner(bondID: bond.id, title: "\(me) kissed you! 💋", body: "💋", group: "k",
                          sound: TouchNotification.kissSound, extra: Theme.style == .matrix ? ["fx": "matrix"] : [:])
        NetLog.shared.log(.send, "Kiss → \(bond.partnerName)")
        noteContact(bondID: bond.id, mine: true)
        haptics.sent()
        return true
    }

    /// Whether this partner's last status lists Kiss notifications as switched off (a build
    /// from before they couldn't be). A kiss still reaches their app, with no banner or
    /// sound, so the sender is told.
    func kissMuted(_ bondID: String) -> Bool {
        partners.first(where: { $0.id == bondID })?.presence?.muted?.contains("k") == true
    }

    /// An iCloud partner, showing their last report (kept on this phone) until a new one comes in.
    func cloudPartner(_ bond: Bond) -> Partner {
        var partner = Partner(bond: bond)
        if let last = PresenceCache.load(bond.id) {
            partner.presence = last
            partner.lastSeen = last.sentAt
            partner.latitude = last.lat
            partner.longitude = last.lng
        }
        return partner
    }

    // MARK: - Watch standing in for the bracelet

    /// The bracelet has been connected since the watch was last woken. Waking starts a workout
    /// on the watch, which always brings its app to the front, so it happens once per real
    /// drop-out: never while the phone just scans for a bracelet (or has none), never with
    /// Bluetooth off, and not again after the watch app is closed until the bracelet has been
    /// back and gone again.
    private static var braceletWasConnected = false

    func updateWatchStandIn(state: BraceletState) {
        guard store.watchStandsIn, !partners.isEmpty else { return }
        if state == .connected {
            Self.braceletWasConnected = true
            if watchStandIn { watch.stopWatchStandIn() }
            return
        }
        guard state == .disconnected || state == .scanning || state == .connecting,
              Self.braceletWasConnected, !watchStandIn else { return }
        Self.braceletWasConnected = false
        watch.startWatchStandIn()
    }

    // MARK: - Notification buttons

    /// "Kiss back", "Touch back" or "Send my heartbeat" on a notification, to the partner it came from.
    func answerNotification(action: String, userInfo: [AnyHashable: Any]) async {
        guard [TouchNotification.touchBackAction, TouchNotification.heartbeatAction,
               TouchNotification.kissBackAction].contains(action) else { return }
        let bg = UIApplication.shared.beginBackgroundTask(withName: "notification-reply")
        defer { UIApplication.shared.endBackgroundTask(bg) }
        if !ready { await bootstrap() }
        let bondID = userInfo[TouchNotification.Key.bond] as? String
            ?? (userInfo["bl"] as? String).flatMap { locator in partners.first { BondCrypto.locator(forCode: $0.id) == locator }?.id }
        guard let bondID, let partner = partners.first(where: { $0.id == bondID }) else { return }
        if action == TouchNotification.kissBackAction {
            // A notification delivered before Kiss back was taken off for partners on the
            // original app can still offer it: a kiss can't reach them, so nothing happens.
            guard !partner.bond.legacy else { return }
            await sendKiss(toBondID: bondID)
        } else if action == TouchNotification.touchBackAction {
            await sendQuickTouch(toBondID: bondID)
        } else {
            // To the partner it came from, without selecting them.
            await sendHeartbeat(toBondID: bondID)
        }
    }

    // MARK: - Saved places

    /// Arrived at a saved place: every partner feels a touch saying so (once per place per
    /// 30 minutes, so hovering at the edge doesn't repeat it).
    private func arrived(at placeID: String) async {
        guard let place = store.savedPlaces.first(where: { $0.id.uuidString == placeID }), place.notifyPartners else { return }
        let key = "arrived-\(placeID)"
        if let last = UserDefaults.standard.object(forKey: key) as? Date, Date().timeIntervalSince(last) < 30 * 60 { return }
        UserDefaults.standard.set(Date(), forKey: key)
        if !ready { await bootstrap() }
        NetLog.shared.log(.send, "Arrived at \(place.name) — telling partners")
        let arrival = TouchMeaning(label: "Arrived at \(place.name)", emoji: "📍", colorRGB: store.profile.colorRGB,
                                   pattern: [120, 120, 120])     // two short taps
        for partner in partners {
            await sendTouch(pattern: arrival.pattern, generation: 2, colorRGB: arrival.colorRGB,
                            toBondID: partner.id, meaning: arrival)
        }
    }

    // MARK: - Lifecycle

    private var bootstrapTask: Task<Void, Never>?

    /// Starts everything up. Safe to call from several places (the app delegate at launch —
    /// also a background launch — and the first screen): it runs once, later callers wait
    /// for it. It can run again only if iCloud wasn't ready (e.g. not signed in yet).
    func bootstrap() async {
        if let running = bootstrapTask { await running.value; return }
        let task = Task { await self.runBootstrap() }
        bootstrapTask = task
        await task.value
        if !ready { bootstrapTask = nil }
    }

    private var inForeground: Bool { UIApplication.shared.applicationState != .background }

    private func runBootstrap() async {
        startTogetherSync()
        loadMyPhoto()
        bracelet.startScanning()
        // The original backend works without iCloud, so start it first and independently.
        startLegacySync()
        // Sharing stays as the user left it (on by default) — it isn't reset by an update.
        if sharingLocation { setLocationSharing(true) }
        iCloudStatus = await relay.accountStatusMessage()
        guard iCloudStatus == nil || FirebaseStore.isConfigured else {
            statusLine = "iCloud is not signed in."
            return
        }
        do {
            myUserID = try await relay.currentUserID()
            // A bond iCloud doesn't return is kept: one bad read used to delete a partner for
            // good. Only one missing for days goes to Recently removed (People), restorable.
            let loaded = await relay.loadBonds(roles: store.cloudBondCodes)
            let bonds = keepPartners(found: loaded.bonds, missing: loaded.missing)
            cloudPartners = bonds.filter { !$0.pending }.map { cloudPartner($0) }
            cloudPartners.forEach { loadCachedPhoto(bondID: $0.id) }
            cloudPending = bonds.filter { $0.pending }
            migrateMeaningLibraries()
            migrateLikesToProfile()
            if selectedPartnerID == nil { selectedPartnerID = partners.first?.id }
            ready = true
            statusLine = "Ready."
            if inForeground { updateKeepAlive() }   // background running can only start in the foreground
            await publishProfile()
            await setOnline(inForeground)
            await refreshAll()
            await resendRecentFailures()
            if inForeground { startCloudPolling() }   // a background launch just handles its push
            if UIApplication.shared.backgroundRefreshStatus != .available {
                NetLog.shared.log(.fail, "Background App Refresh is off for this app",
                                  "Turn it on in Settings → General → Background App Refresh, or touches can't wake the bracelet while the app is closed")
            }
            // A join link tapped before the app was ready (cold launch).
            if let code = AppModel.pendingJoinCode {
                AppModel.pendingJoinCode = nil
                await joinBond(code: code)
            }
        } catch {
            statusLine = "iCloud error: \(error.localizedDescription)"
        }
    }

    /// Foreground / background: presence on both backends, and the original backend's
    /// sync loop runs only while the app is active.
    func setActive(_ active: Bool) async {
        location.setBackground(!active)
        if active {
            // On screen means unlocked: read the saved history first, if the app was started
            // while the iPhone was locked (in case the unlock notice hasn't come yet).
            loadArchivesIfNeeded()
            // Private Space messages and photos are kept 72 hours.
            var chats = messagesByBond
            if ChatArchive.expire(&chats) { messagesByBond = chats; ChatArchive.save(chats) }
            await refreshICloudStatus()   // the user may have just signed into iCloud
            updateKeepAlive()
            // Restart the loops so they drop from the slow background pace straight away.
            stopLegacySync()
            stopCloudPolling()
            startLegacySync()
            await legacySetOnline(true)
            await setOnline(true)
            await refreshAll()
            requestPartnerLocations()
            startCloudPolling()
            await processWidgetRequests()   // sends the widget queued while the app wasn't running
        } else if keeper.running || location.running {
            // Kept alive in the background (by the keep-alive, or by live location sharing): keep syncing (slowly — see the poll loops; pushes
            // alone can be throttled or dropped) and stay online, so touches still reach the
            // bracelet.
            startCloudPolling()
        } else {
            stopLegacySync()
            stopCloudPolling()
            await legacySetOnline(false)
            await setOnline(false)
        }
    }

    func setOnline(_ online: Bool) async {
        lastOnline = online
        await publishPresence(force: true)
    }

    private var lastOnline = true
    /// Whether each cloud partner's bracelet is connected, from their presence.
    var partnerBraceletConnected: [String: Bool] = [:]
    private var statusWatch = Set<AnyCancellable>()
    private var lastPublished: PresenceInfo?
    private var lastPresencePush = Date.distantPast

    /// This phone's status snapshot for partners: online, shared location + when it was
    /// taken + speed, phone battery/charging, bracelet connected/battery/last connected.
    private func currentPresence() -> PresenceInfo {
        var info = PresenceInfo(online: lastOnline)
        if sharingLocation, let fix = location.lastLocation {
            info.lat = fix.coordinate.latitude
            info.lng = fix.coordinate.longitude
            info.locationAt = fix.timestamp
            // No new fix for a minute means we've stopped (the distance filter only reports
            // movement) — say so, rather than leaving the last speed showing.
            info.speed = Date().timeIntervalSince(fix.timestamp) < 60 ? location.speed : 0
        }
        let device = UIDevice.current
        if device.batteryLevel >= 0 { info.phoneBattery = Double(device.batteryLevel) }
        if device.batteryState != .unknown {
            info.phoneCharging = device.batteryState == .charging || device.batteryState == .full
        }
        info.bracelet = bracelet.isReady
        info.braceletBattery = bracelet.batteryPercent
        info.braceletLastConnected = bracelet.isReady ? Date() : bracelet.lastConnectedAt
        info.watchStandIn = watchStandIn
        if UserDefaults.standard.object(forKey: "shareWeather") as? Bool ?? true { info.weather = myWeather }
        if UserDefaults.standard.object(forKey: "shareMood") as? Bool ?? true { info.mood = myMoodShare() } else { info.moodOff = true }
        if !sharingLocation { info.locationOff = true }
        let muted = NotificationKind.mutedGroups
        if !muted.isEmpty { info.muted = muted }
        return info
    }

    /// Looks up the weather here (every 30 minutes at most) for the status snapshot.
    func refreshMyWeather() async {
        guard UserDefaults.standard.object(forKey: "shareWeather") as? Bool ?? true else { return }
        if let w = myWeather, Date().timeIntervalSince(w.fetchedAt) < 30 * 60 { return }
        guard let fix = location.roughFix else { return }
        if let w = await WeatherFetcher.shared.weather(at: fix, key: "me") { myWeather = w }
    }

    /// The weather where each partner is, from the location they share (looked up on this
    /// phone, every 30 minutes at most).
    func refreshPartnerWeather() async {
        for p in partners {
            guard let lat = p.latitude, let lng = p.longitude else { continue }
            if let w = await WeatherFetcher.shared.weather(at: CLLocation(latitude: lat, longitude: lng), key: p.id) {
                if partnerWeather[p.id] != w { partnerWeather[p.id] = w }
            }
        }
    }

    /// Their weather: looked up here from their location, else what their phone shares.
    func weather(for partner: Partner) -> WeatherInfo? {
        partnerWeather[partner.id] ?? partner.presence?.weather
    }

    /// Writes the status snapshot to every iCloud partner. `force: false` (location updates)
    /// is throttled to one every 15 s.
    func publishPresence(force: Bool) async {
        guard !cloudPartners.isEmpty else { return }
        // On screen every 15 s while moving, every 2 min while still; in the background every
        // 30 s / 3 min (unless something changed).
        let moving = (location.speed ?? 0) > 0.5 && Date().timeIntervalSince(location.lastLocation?.timestamp ?? .distantPast) < 60
        let interval: TimeInterval = inBackground ? (moving ? 30 : 180) : (moving ? 15 : 120)
        if !force, Date().timeIntervalSince(lastPresencePush) < interval { return }
        lastPresencePush = Date()
        await refreshMyWeather()
        await refreshBatteryIfDue()
        let info = currentPresence()
        lastPublished = info
        for partner in cloudPartners {
            try? await relay.sendPresence(info, bond: partner.bond)
        }
    }

    /// Republishes when something worth showing changes: the bracelet connects or drops (also
    /// while the phone is locked — the Bluetooth event wakes the app; partners then know
    /// whether to buzz this phone), its battery moves 5 %, the phone's battery moves 5 %, or
    /// the phone is plugged in / unplugged.
    private func watchStatusForPresence() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        let center = NotificationCenter.default
        Publishers.MergeMany([
            bracelet.$state.map { _ in () }.eraseToAnyPublisher(),
            bracelet.$batteryPercent.map { _ in () }.eraseToAnyPublisher(),
            center.publisher(for: UIDevice.batteryLevelDidChangeNotification).map { _ in () }.eraseToAnyPublisher(),
            center.publisher(for: UIDevice.batteryStateDidChangeNotification).map { _ in () }.eraseToAnyPublisher(),
        ])
        .debounce(for: .seconds(2), scheduler: DispatchQueue.main)
        .sink { [weak self] in Task { @MainActor in await self?.publishIfStatusChanged() } }
        .store(in: &statusWatch)
    }

    private func publishIfStatusChanged() async {
        guard !cloudPartners.isEmpty else { return }
        let now = currentPresence()
        if let last = lastPublished {
            let bracelet = now.bracelet != last.bracelet
            let braceletBattery = abs((now.braceletBattery ?? -100) - (last.braceletBattery ?? -100)) >= 5
            let phoneBattery = abs((now.phoneBattery ?? -1) - (last.phoneBattery ?? -1)) >= 0.05
            let charging = now.phoneCharging != last.phoneCharging
            guard bracelet || braceletBattery || phoneBattery || charging else { return }
        }
        let task = UIApplication.shared.beginBackgroundTask(withName: "status-presence")
        await publishPresence(force: true)
        UIApplication.shared.endBackgroundTask(task)
    }

    /// Starts polling iCloud bonds while foregrounded (no-op if already running, or if there's
    /// no iCloud partner or open invite). A direct push wakes the app from the background.
    func startCloudPolling() {
        guard cloudPollTask == nil, !cloudPartners.isEmpty || !cloudPending.isEmpty else { return }
        cloudPollTask = Task { [weak self] in
            while !Task.isCancelled {
                // Every 4 s on screen; every 20 s kept running in the background (a partner's
                // touch also arrives as a push).
                let background = self?.inBackground ?? false
                try? await Task.sleep(nanoseconds: background ? 20_000_000_000 : 4_000_000_000)
                if Task.isCancelled { break }
                await self?.refreshAll()
                await self?.publishPresence(force: false)   // keeps location / speed fresh (throttled)
            }
        }
    }

    func stopCloudPolling() {
        cloudPollTask?.cancel()
        cloudPollTask = nil
    }

    // MARK: - Partners

    /// As the original: at most three partners — the bracelet has three partner slots.
    static let maxPartners = 3
    private var partnerLimitMessage: String? {
        partners.count + cloudPending.count >= Self.maxPartners
            ? "You can have up to \(Self.maxPartners) partners — one for each of the bracelet's slots. Remove one in My people first."
            : nil
    }

    /// Creates an iCloud bond and its invite link. Returns an error message when it can't
    /// (chiefly: not signed into iCloud), so the UI can show it instead of a dead end.
    /// `forExistingPartner`: an invite to move an original-app partner (already counted) to iCloud.
    @discardableResult
    func createBond(forExistingPartner: Bool = false) async -> String? {
        if !forExistingPartner, let full = partnerLimitMessage { return full }
        iCloudStatus = await relay.accountStatusMessage()
        if let msg = await relay.pairingBlockedMessage() { return msg }
        if myUserID.isEmpty { myUserID = (try? await relay.currentUserID()) ?? "" }
        do {
            let (bond, url) = try await relay.createBond(
                displayName: store.profile.name.isEmpty ? "Me" : store.profile.name, myUserID: myUserID,
                colorRGB: store.profile.colorRGB, pushToken: myPushToken)
            store.cloudBondCodes[bond.id] = true
            cloudPending.append(bond)
            pendingInviteURL = url
            startCloudPolling()           // notice the moment the partner joins
            return nil
        } catch {
            statusLine = "Couldn't create bond: \(error.localizedDescription)"
            return "Couldn't create the invite: \(error.localizedDescription)"
        }
    }

    /// Joins a bond by its code (typed, or from a tapped invite link).
    @discardableResult
    func joinBond(code rawCode: String) async -> String? {
        let code = CloudRelay.normalize(rawCode)
        if store.cloudBondCodes[code] == true {
            return "That's your own invite code — send it to your partner so they can join."
        }
        if store.cloudBondCodes[code] == nil, partners.count >= Self.maxPartners, let full = partnerLimitMessage {
            return full
        }
        if store.cloudBondCodes[code] == false, cloudPartners.contains(where: { $0.id == code }) {
            selectedPartnerID = code      // already paired with this code
            return nil
        }
        iCloudStatus = await relay.accountStatusMessage()
        if let msg = await relay.pairingBlockedMessage() { return msg }
        if myUserID.isEmpty { myUserID = (try? await relay.currentUserID()) ?? "" }
        do {
            let me = store.profile.name.isEmpty ? "Me" : store.profile.name
            let bond = try await relay.joinBond(code: code, displayName: me,
                                                colorRGB: store.profile.colorRGB, pushToken: myPushToken)
            store.cloudBondCodes[bond.id] = false
            if !cloudPartners.contains(where: { $0.id == bond.id }) { cloudPartners.append(cloudPartner(bond)) }
            cloudPending.removeAll { $0.id == bond.id }
            selectedPartnerID = bond.id
            profileSyncedBondIDs.remove(bond.id)
            await publishProfile()
            await refreshAll()            // picks up the inviter's profile + push token
            startCloudPolling()
            // Tell the inviter straight away (wakes their phone so it sees us join).
            await pushPartner(bondID: bond.id, title: "\(me) connected with you", body: "You're paired 💞")
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// A join code from a link tapped while the app was launching, held until ready.
    static var pendingJoinCode: String?

    /// Routes a tapped invite link in. If still starting, the code is joined after bootstrap.
    func handleOpenURL(_ url: URL) {
        guard let code = CloudRelay.code(fromURL: url) else { return }
        if ready { Task { await joinBond(code: code) } }
        else { AppModel.pendingJoinCode = code }
    }

    // MARK: - Sending a touch

    private func bond(for id: String?) -> Bond? {
        if let id { return partners.first { $0.id == id }?.bond }
        return activeBond
    }

    /// Sends a touch to a bond (the selected partner when `toBondID` is nil): iCloud partners
    /// get an encrypted relay record, original-app partners go through the Bond API. Records
    /// it to the local feed either way.
    ///
    /// Unless `meaning` is given (or `matchMeaning` is false), the touch is first checked
    /// against the partner's saved meanings: a close match is sent *as* that meaning — its
    /// colours and name, and for an original-app partner by meaning id, so their bracelet
    /// plays it as the meaning.
    ///
    /// Returns whether it was sent (for the widget's Sent / Failed).
    @discardableResult
    func sendTouch(pattern: [Int], generation: Int = 2, colorRGB: Int, endColorRGB: Int? = nil,
                   toBondID: String? = nil, meaning given: TouchMeaning? = nil, matchMeaning: Bool = true,
                   heartbeatBPM: Int? = nil, effect: String? = nil) async -> Bool {
        guard let bond = bond(for: toBondID) else { return false }
        // Finish sending even if the app goes to the background meanwhile (e.g. a touch
        // made on the bracelet while the phone is locked).
        let bg = UIApplication.shared.beginBackgroundTask(withName: "send-touch")
        defer { UIApplication.shared.endBackgroundTask(bg) }

        let meaning = given ?? (matchMeaning ? matchingMeaning(pattern: pattern, generation: generation,
                                                               in: meanings(for: bond)) : nil)
        // Sent from Matrix mode (iCloud partners): a glitchy touch in code green, and it
        // plays in Matrix mode on their phone.
        let matrix = Theme.style == .matrix && !bond.legacy && heartbeatBPM == nil && effect == nil
        if let meaning, given == nil {
            NetLog.shared.log(.ok, "Touch matches \"\(meaning.label)\" — sending it as that meaning")
        }
        // A meaning goes out as itself: its own pattern and colours.
        let gen = meaning?.touchGeneration ?? generation
        let raw = meaning?.pattern ?? pattern
        var touch = TouchMessage(bondID: bond.id, senderID: myUserID,
                                 pattern: matrix ? Glitch.pattern(raw, generation: gen) : raw,
                                 generation: gen,
                                 colorRGB: matrix ? Glitch.green : meaning?.colorRGB ?? colorRGB,
                                 endColorRGB: matrix ? Glitch.deepGreen : meaning?.endColorRGB ?? endColorRGB,
                                 meaningLabel: meaning?.label, meaningEmoji: meaning?.emoji,
                                 heartbeatBPM: heartbeatBPM, effect: matrix ? TouchMessage.matrixEffect : effect)
        touch.delivery = .sending
        // Felt leaving: a firm double knock (heartbeats have their own beat).
        if heartbeatBPM == nil { haptics.sent() }
        recordTouch(touch)          // listed straight away as "Sending…"
        return await transmit(touch, bond: bond, meaning: meaning)
    }

    /// Sends a touch already in history and updates its delivery status (Sent, or Failed).
    /// Returns whether it was sent.
    @discardableResult
    private func transmit(_ touch: TouchMessage, bond: Bond, meaning: TouchMeaning?) async -> Bool {
        let route = bond.legacy ? "original Bond API" : "iCloud"
        NetLog.shared.log(.send, "Send \(meaning.map { "\"\($0.label)\"" } ?? "touch") → \(bond.partnerName) (\(route))",
                          "gen \(touch.generation), \(touch.pattern.count) samples")
        do {
            if bond.legacy, let serverID = meaning?.serverID {
                // The original app sends a saved meaning by id; the partner's bracelet then
                // lights and buzzes it as that meaning.
                try await BondBackend.sendMeaningTouch(bondId: bond.id, meaningId: serverID,
                                                       bearer: try await legacyToken())
                updateHistory(touch.id) { $0.delivery = .sent }
            } else if bond.legacy {
                // As the original: the server tells us which saved meaning it matched.
                let matched = try await legacySendTouch(touch, bond: bond)
                updateHistory(touch.id) { t in
                    t.delivery = .sent
                    if let matched, t.meaningLabel == nil { t.meaningLabel = matched.label; t.meaningEmoji = matched.emoji }
                }
            } else {
                let seq = try await relay.sendTouch(touch, bond: bond)
                updateHistory(touch.id) { $0.delivery = .sent; $0.ringSeq = seq }
                askForRatingIfDue()
                NetLog.shared.log(.ok, "Touch → iCloud accepted", "\(bond.partnerName)")
                // Wake their phone right away (CloudKit's own push can lag in deep sleep).
                let me = store.profile.name.isEmpty ? "Someone" : store.profile.name
                if let bpm = touch.heartbeatBPM {
                    await pushPartner(bondID: bond.id, title: "\(me)'s heartbeat", body: "\(bpm) BPM", touch: touch, group: "h")
                } else if touch.meaningEmoji == "📍", let label = touch.meaningLabel {
                    await pushPartner(bondID: bond.id, title: "\(me) arrived", body: label, touch: touch, group: "a")
                } else {
                    let body = touch.meaningLabel.map { "\(touch.meaningEmoji ?? "") \($0)".trimmingCharacters(in: .whitespaces) } ?? "❤️"
                    await pushPartner(bondID: bond.id, title: "\(me) touched you", body: body, touch: touch)
                }
            }
            return true
        } catch {
            updateHistory(touch.id) { $0.delivery = .failed }
            statusLine = "Send failed: \(error.localizedDescription)"
            NetLog.shared.log(.fail, "Send touch failed (\(route))", error.localizedDescription)
            return false
        }
    }

    /// Once, after 25 touches sent, the App Store rating prompt (iOS decides whether to show it).
    private func askForRatingIfDue() {
        let count = UserDefaults.standard.integer(forKey: "TouchesSent") + 1
        UserDefaults.standard.set(count, forKey: "TouchesSent")
        guard count == 25, UIApplication.shared.applicationState == .active,
              let scene = UIApplication.shared.connectedScenes.first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene
        else { return }
        SKStoreReviewController.requestReview(in: scene)
    }

    /// Changes one history entry and saves.
    func updateHistory(_ id: UUID, _ change: (inout TouchMessage) -> Void) {
        guard let i = history.firstIndex(where: { $0.id == id }) else { return }
        change(&history[i])
        TouchArchive.save(history)
    }

    /// Sends a failed touch again (same touch, so it isn't listed twice).
    func resend(_ touch: TouchMessage) async {
        guard touch.delivery == .failed, let bond = bond(for: touch.bondID) else { return }
        let bg = UIApplication.shared.beginBackgroundTask(withName: "resend-touch")
        defer { UIApplication.shared.endBackgroundTask(bg) }
        updateHistory(touch.id) { $0.delivery = .sending }
        let meaning = touch.meaningLabel.flatMap { label in meanings(for: bond).first { $0.label == label } }
        await transmit(touch, bond: bond, meaning: meaning)
    }

    /// As the original: touches that failed in the last 15 minutes are sent again when the
    /// app starts (older ones stay Failed — tap to retry).
    func resendRecentFailures() async {
        let recent = history.filter { $0.delivery == .failed && Date().timeIntervalSince($0.sentAt) < 15 * 60 }
        for t in recent { await resend(t) }
    }

    /// A touch that arrived but didn't play. It may not be in history yet (the original
    /// backend's sync delivers first), so it's flagged when it's added.
    private func markMissed(_ id: UUID) {
        if historyIDs.contains(id) { updateHistory(id) { $0.missed = true } } else { missedPending.insert(id) }
    }

    /// Marks our touches the partner's phone has received as Seen.
    private func markSeen(bondID: String, upTo seen: Int) {
        var changed = false
        for i in history.indices where history[i].bondID == bondID && history[i].delivery == .sent {
            if let seq = history[i].ringSeq, seq <= seen { history[i].delivery = .seen; changed = true }
        }
        if changed { TouchArchive.save(history) }
    }

    /// The rainbow wave: a light running up and down the bar six times (one bar LED per 50 ms
    /// on a Bond Touch More), going through the whole rainbow as it does.
    static let rainbowWave: [Int] = {
        let up = Array(0..<TouchPattern.positions), down = Array(up.reversed().dropFirst().dropLast())
        return Array(repeating: up + down, count: 6).flatMap { $0 }.map { TouchPattern.sample([$0]) }
    }()

    func rainbowWaveTouch() -> TouchMessage {
        TouchMessage(senderID: myUserID, pattern: Self.rainbowWave, generation: 3, colorRGB: 0xFF0000,
                     endColorRGB: 0xB000FF, meaningLabel: "Rainbow wave", meaningEmoji: "🌈", effect: "rainbow")
    }

    /// Sends the rainbow wave (partners on older builds get a red → violet wave).
    @discardableResult
    func sendRainbowWave(toBondID: String? = nil) async -> Bool {
        let t = rainbowWaveTouch()
        return await sendTouch(pattern: t.pattern, generation: 3, colorRGB: t.colorRGB, endColorRGB: t.endColorRGB,
                               toBondID: toBondID, matchMeaning: false, effect: "rainbow")
    }

    /// Sends a saved meaning (Touch Language) — by id to an original-app partner, as a
    /// labelled touch over iCloud. Returns whether it was sent.
    @discardableResult
    func sendMeaning(_ meaning: TouchMeaning, toBondID: String? = nil) async -> Bool {
        await sendTouch(pattern: meaning.pattern, generation: meaning.touchGeneration,
                        colorRGB: meaning.colorRGB, endColorRGB: meaning.endColorRGB,
                        toBondID: toBondID, meaning: meaning)
    }

    // MARK: - Profile

    /// Pushes the user's profile (name, colour, photo) to every partner: the original backend
    /// and each iCloud bond.
    func publishProfile() async {
        let p = store.profile
        guard p.isComplete else { return }
        legacyPublishProfile(name: p.name, colorRGB: p.colorRGB)
        for partner in cloudPartners {
            try? await relay.sendProfile(name: p.name, colorRGB: p.colorRGB, photo: myPhotoFileURL,
                                         pushToken: myPushToken, meanings: sharedLibrary(partner.id),
                                         about: p.about, bond: partner.bond, senderID: myUserID)
        }
    }

    /// iOS handed us a fresh APNs device token — remember it and push it out to partners so
    /// they can wake this phone directly when they touch.
    func updatePushToken(_ hex: String) {
        guard hex != myPushToken else { return }
        myPushToken = hex
        Task { await publishProfile() }
    }

    /// Wakes a cloud partner's phone directly via APNs (no-op if their token or our key is
    /// missing — CloudKit's own push still covers that case).
    ///
    /// A touch rides inside the push, sealed with the bond's key, so the partner's phone can
    /// play it on their bracelet the moment it wakes — no iCloud fetch first (a background
    /// wake only gets a few seconds). The bond is named by its opaque locator, never its code.
    func pushPartner(bondID: String, title: String, body: String, touch: TouchMessage? = nil,
                     group: String = "t", sound: String = TouchNotification.sound,
                     extra more: [String: Any] = [:]) async {
        guard let token = partnerPushTokens[bondID], !token.isEmpty else { return }
        let locator = BondCrypto.locator(forCode: bondID)
        // "g": the kind, so an open app can tell a chat message from everything else.
        // "sn": the sender's name, so their phone shows it as a message from them (and Siri
        // and CarPlay say who it's from).
        var extra: [String: Any] = more.merging(["bl": locator, "g": group,
                                                 "sn": store.profile.name.isEmpty ? "Someone" : store.profile.name]) { $1 }
        if let touch, let sealed = BondCrypto.seal(touch, code: bondID) { extra["bt"] = sealed.base64EncodedString() }
        // They've switched this kind of notification off: a silent push, so their phone
        // still picks it up right away, with no banner or sound. It carries the same data as
        // the banner would — a kiss exists only in its push, and without its kind their app
        // couldn't tell it was one.
        if partners.first(where: { $0.id == bondID })?.presence?.muted?.contains(group) == true {
            _ = await APNsClient.shared.sendBackground(toDeviceToken: token, extra: extra)
            return
        }
        // Their bracelet is connected → it plays the touch; don't buzz their phone too.
        let silent = partnerBraceletConnected[bondID] == true
        await APNsClient.shared.send(toDeviceToken: token, title: title, body: body, silent: silent,
                                     sound: sound, collapseID: "\(group)-\(locator.prefix(16))",
                                     category: touch == nil ? TouchNotification.partnerCategory : TouchNotification.category,
                                     extra: extra)
    }

    /// The touch carried in a partner's push, decrypted with that bond's key.
    private func touchFromPush(_ userInfo: [AnyHashable: Any]) -> TouchMessage? {
        guard let locator = userInfo["bl"] as? String, let b64 = userInfo["bt"] as? String,
              let data = Data(base64Encoded: b64),
              let partner = cloudPartners.first(where: { BondCrypto.locator(forCode: $0.id) == locator }),
              let sent = BondCrypto.open(TouchMessage.self, from: data, code: partner.id) else { return nil }
        // Same id and sender form as when it's fetched from iCloud, so it's never doubled.
        let partnerRole = partner.bond.isOwner ? "B" : "A"
        return TouchMessage(id: sent.id, bondID: partner.id, senderID: "\(partner.id)-\(partnerRole)",
                            pattern: sent.pattern, generation: sent.generation, colorRGB: sent.colorRGB,
                            endColorRGB: sent.endColorRGB, sentAt: sent.sentAt,
                            meaningLabel: sent.meaningLabel, meaningEmoji: sent.meaningEmoji,
                            heartbeatBPM: sent.heartbeatBPM, effect: sent.effect)
    }

    /// Plays a partner's incoming touch on the bracelet (or the phone) once — however many
    /// ways it arrives (push, iCloud fetch, original backend) — from any partner, in their
    /// slot, up to 15 minutes old (as the original app), and not during Do Not Disturb.
    private var deliveredTouchIDs: Set<UUID> = []
    func deliver(_ touch: TouchMessage, notify: Bool = true) {
        // A heartbeat is live: it plays only within 2 minutes (it's still kept in history).
        let maxAge: TimeInterval = touch.heartbeatBPM == nil ? 15 * 60 : 120
        guard deliveredTouchIDs.insert(touch.id).inserted else { return }
        // Not played — too old, or Do Not Disturb: flagged Missed in history, as the original.
        if Date().timeIntervalSince(touch.sentAt) >= maxAge || store.quiet() {
            if store.quiet() {
                NetLog.shared.log(.recv, "Do Not Disturb — touch not played", partners.first { $0.id == touch.bondID }?.displayName ?? "")
            }
            markMissed(touch.id)
            return
        }
        feel(touch)
        watch.forward(touch)
        // A touch that didn't come with its own push (picked up from iCloud, or from an
        // original-app partner) still gets the rich notification on the phone and the watch.
        if notify { Task { await notifyTouch(touch) } }
    }

    /// Unbonds: deletes the iCloud bond (owner only) or cancels the original-app bond, and
    /// drops the partner locally.
    func removeBond(_ bond: Bond) async {
        if bond.legacy { await legacyCancelBond(bond); return }
        do {
            try await relay.deleteBond(bond)
            cloudPartners.removeAll { $0.id == bond.id }
            cloudPending.removeAll { $0.id == bond.id }
            store.cloudBondCodes[bond.id] = nil
            if selectedPartnerID == bond.id { selectedPartnerID = partners.first?.id }
            // The shared Us data (Where we stand included) goes with the bond; it can be
            // exported first (UnbondExport).
            if !bond.pending {
                together.remove(bond.id)
                var known = StandPeople.known()
                known[bond.id] = nil
                StandPeople.saveKnown(known)
                await refreshStandLinks()
            }
        } catch {
            statusLine = "Couldn't remove: \(error.localizedDescription)"
        }
    }

    // MARK: - Receiving

    /// A partner's push — possibly with the app just launched in the background. Finishes
    /// starting up if needed, plays the touch the push carries straight away, syncs the rest,
    /// then waits until the bracelet has the whole touch before letting iOS suspend the app.
    func handleRemoteNotification(_ userInfo: [AnyHashable: Any] = [:]) async {
        if !ready { await bootstrap() }
        if await answerRefresh(userInfo) { return }
        // A kiss with the app open: it lands on screen (the banner isn't shown in the app).
        if userInfo["g"] as? String == "k", let locator = userInfo["bl"] as? String,
           let partner = partners.first(where: { BondCrypto.locator(forCode: $0.id) == locator }) {
            receivedKiss(from: partner, matrix: userInfo["fx"] as? String == "matrix")
        }
        if let touch = touchFromPush(userInfo) {
            NetLog.shared.log(.recv, "Touch in push ← \(partners.first { $0.id == touch.bondID }?.displayName ?? "partner")")
            recordTouches([touch])
            deliver(touch, notify: false)    // the push itself is the notification
        }
        await refreshAll()
        await bracelet.waitUntilIdle(timeout: 8)
    }

    func refreshAll() async {
        defer {
            checkMeetings()
            scheduleNudgesSoon()
            autoLinkPartners()
            Task { await refreshPartnerWeather() }
        }
        // An invite we created: once the partner's profile appears, they've joined — make
        // them a partner (no relaunch needed).
        for bond in cloudPending {
            guard let name = await relay.joinedPartnerName(bond) else { continue }
            var joined = bond
            joined.pending = false
            joined.partnerName = name
            cloudPending.removeAll { $0.id == bond.id }
            if !cloudPartners.contains(where: { $0.id == joined.id }) { cloudPartners.append(cloudPartner(joined)) }
            if selectedPartnerID == nil { selectedPartnerID = joined.id }
            if pendingInviteURL.flatMap(CloudRelay.code(fromURL:)) == joined.id { pendingInviteURL = nil }
            NetLog.shared.log(.ok, "\(name) joined your invite (iCloud)")
        }
        // Make sure every cloud partner — including one who just accepted an invite — has
        // this device's current profile (name, colour, photo, push token) once per launch.
        let unsent = cloudPartners.filter { !profileSyncedBondIDs.contains($0.id) }
        if !unsent.isEmpty {
            let p = store.profile
            for partner in unsent {
                do {
                    try await relay.sendProfile(name: p.name.isEmpty ? "Me" : p.name, colorRGB: p.colorRGB,
                                                photo: myPhotoFileURL, pushToken: myPushToken,
                                                meanings: sharedLibrary(partner.id), about: p.about,
                                                bond: partner.bond, senderID: myUserID)
                    profileSyncedBondIDs.insert(partner.id)   // only once it actually landed
                } catch {
                    NetLog.shared.log(.fail, "iCloud: profile not sent", error.localizedDescription)
                }
            }
        }
        // Over a snapshot of ids: each pass waits on iCloud, and a partner can be removed (or
        // the list reordered) meanwhile, so they're looked up again after the wait.
        for partnerID in cloudPartners.map({ $0.id }) {
            guard let partner = cloudPartners.first(where: { $0.id == partnerID }) else { continue }
            // Private Space can't be saved while the iPhone is locked (its files are closed
            // then, by design), so chat waits on the server until it's unlocked. Touches are
            // still fetched: playing them on the bracelet is the point.
            loadArchivesIfNeeded()
            let locked = !UIApplication.shared.isProtectedDataAvailable
            guard let events = try? await relay.fetchNewEvents(bond: partner.bond, myUserID: myUserID,
                                                               holdMessages: locked) else { continue }
            guard let index = cloudPartners.firstIndex(where: { $0.id == partnerID }) else { continue }
            recordTouches(events.touches.map { var t = $0; t.bondID = partner.id; return t })
            if !events.touches.isEmpty {
                NetLog.shared.log(.recv, "Received \(events.touches.count) touch(es) ← \(partner.displayName) (iCloud)")
            }
            if !events.messages.isEmpty {
                appendChat(events.messages, bondID: partner.id)
            }
            if let name = events.partnerName { cloudPartners[index].displayName = name }
            if let color = events.partnerColorRGB { cloudPartners[index].colorRGB = color }
            if let photo = events.partnerPhoto { setPartnerPhoto(photo, bondID: partner.id) }
            if let token = events.partnerPushToken, !token.isEmpty { partnerPushTokens[partner.id] = token }
            if let seen = events.partnerSeenTouch { markSeen(bondID: partner.id, upTo: seen) }
            if let seen = events.partnerSeenMessage { partnerSeenMessage[partner.id] = seen }
            if let shared = events.partnerMeanings { mergeMeanings(shared, bondID: partner.id) }
            if let about = events.partnerAbout, store.partnerAbout[partner.id] != about { store.partnerAbout[partner.id] = about }
            noteStandPerson(bondID: partner.id, personID: events.partnerPersonID, links: events.partnerLinks)
            receiveTogether(space: events.space, board: events.board, bondID: partner.id)
            if let incoming = events.presence {
                // Anything this snapshot lacks stays as last reported, with its own time.
                let p = incoming.merged(over: cloudPartners[index].presence)
                PresenceCache.save(p, for: partner.id)
                cloudPartners[index].presence = p
                cloudPartners[index].online = p.online
                cloudPartners[index].lastSeen = p.sentAt
                // Kept until a newer fix; cleared only when they switch sharing off.
                cloudPartners[index].latitude = p.lat
                cloudPartners[index].longitude = p.lng
                // Their bracelet — or their watch standing in for it — plays touches, so pushes
                // to them go quietly.
                if p.bracelet != nil || p.watchStandIn != nil {
                    partnerBraceletConnected[partner.id] = (p.bracelet ?? false) || (p.watchStandIn ?? false)
                }
            }

            // Every partner's touches play, each in its own slot (as the original app); `deliver`
            // skips stale ones, repeats (already played from a push) and Do Not Disturb.
            events.touches.forEach { deliver($0) }
            // A heartbeat from an older build (its own record, not in the touch ring): listed
            // in history like any heartbeat, and played if fresh.
            if let bpm = events.latestBPM, let at = events.latestBPMAt {
                let hb = heartbeatTouch(bpm: bpm, bondID: partner.id, senderID: "\(partner.id)-\(partner.bond.isOwner ? "B" : "A")",
                                        id: TouchMessage.stableID(from: "hb-\(partner.id)-\(Int(at.timeIntervalSince1970))"),
                                        sentAt: at)
                recordTouch(hb)
                deliver(hb)
            }
        }
        // Where we stand: tell partners when who I'm bonded with changed (as hashes), and keep
        // group items the same in every pair space of a group.
        await refreshStandLinks()
        syncStandGroups()
        // Us changes whose upload failed earlier go out again (nothing to do when none wait).
        await retryUnsentTogether()
    }

    // MARK: - Heartbeat (a button press sends 5 s of your heartbeat)

    /// Sends the user's current heartbeat to a partner (the selected one when `toBondID` is
    /// nil, and without changing who is selected), once: their bracelet beats at that rate
    /// for 5 seconds. iCloud partners get a heartbeat record; a partner on the original app
    /// gets it as a touch in the same rhythm.
    /// `heartbeatSend` says how far it is: on its way, then (only once the send went through)
    /// beating for 5 s. A send that fails ends it at once.
    /// Returns the BPM sent, or nil (with `statusLine` explaining why) when it couldn't.
    @discardableResult
    func sendHeartbeat(toBondID: String? = nil) async -> Int? {
        guard let bond = bond(for: toBondID) else { statusLine = "Choose a partner first."; return nil }
        await heart.requestAuthorization()
        guard heart.authorized else {
            statusLine = "Allow heart-rate access in Health to send your heartbeat."
            return nil
        }
        guard let bpm = await heart.latestBPM() else {
            statusLine = "No recent heart rate. Wear your Apple Watch, then try again."
            return nil
        }
        heartbeatSendCount += 1
        let this = heartbeatSendCount
        sendingHeartbeat = true
        heartbeatSend = HeartbeatSend(bondID: bond.id, bpm: bpm)
        statusLine = ""
        // It goes as a touch tagged with the BPM: over iCloud the EKG itself (in the touch ring
        // and inside the push, so it plays right away and shows in history on both phones);
        // to an original-app partner, a press per beat (their app only knows touches).
        let sent: Bool
        if bond.legacy {
            sent = await sendTouch(pattern: EKG.onOff(bpm: bpm), generation: 2, colorRGB: EKG.colorRGB,
                                   toBondID: bond.id, matchMeaning: false, heartbeatBPM: bpm)
        } else {
            sent = await sendTouch(pattern: EKG.samples(bpm: bpm), generation: 3, colorRGB: EKG.colorRGB,
                                   toBondID: bond.id, matchMeaning: false, heartbeatBPM: bpm)
        }
        guard sent else {
            // Nothing is beating over there: stop at once and say why (a newer send keeps its own state).
            if heartbeatSendCount == this { sendingHeartbeat = false; heartbeatSend = nil }
            statusLine = statusLine.hasPrefix("Send failed") ? "Heartbeat " + statusLine.lowercased()
                                                             : "Couldn't send your heartbeat."
            return nil
        }
        // It went through: only from now does their bracelet beat, for 5 s.
        if heartbeatSendCount == this {
            heartbeatSend?.delivered = true
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                if self.heartbeatSendCount == this { self.sendingHeartbeat = false; self.heartbeatSend = nil }
            }
        }
        return bpm
    }
}
