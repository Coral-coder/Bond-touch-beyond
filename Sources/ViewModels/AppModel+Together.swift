import Foundation
import SwiftUI
import UserNotifications

/// The Us space for each partner (see `TogetherSpace`), kept on this phone and synced with
/// the partner's phone through iCloud. Edits save at once and go up a moment later (a quick
/// run of edits sends once), with a silent push so the partner's phone picks them up.
@MainActor
final class TogetherStore: ObservableObject {
    @Published private(set) var spaces: [String: TogetherSpace] = [:]
    @Published private(set) var boards: [String: Whiteboard] = [:]

    /// Called (debounced) with a bond whose space or board changed here.
    var onLocalChange: ((String, _ space: Bool, _ board: Bool) -> Void)?
    /// Called once the saved files have been read after a start with the iPhone locked.
    var onFilesRead: (() -> Void)?

    private var pending: [String: (space: Bool, board: Bool)] = [:]
    private var flush: Task<Void, Never>?

    /// False when the app was started with the iPhone locked (a push, the bracelet): the files
    /// are closed then, by design. Until they've been read, once it's unlocked, nothing is
    /// written to them, so a near-empty state never replaces what was saved.
    private(set) var filesRead = true
    /// A save that didn't reach its file (the iPhone locked later): done again once it's unlocked.
    private var spacesUnsaved = false
    private var boardsUnsaved = false
    /// Bonds forgotten before the files were read: left out when they are.
    private var forgotten: Set<String> = []
    private var unlockWatch: NSObjectProtocol?

    init() {
        filesRead = UIApplication.shared.isProtectedDataAvailable
        if filesRead {
            spaces = Self.load([String: TogetherSpace].self, "together.json") ?? [:]
            boards = Self.load([String: Whiteboard].self, "whiteboards.json") ?? [:]
        }
        unlockWatch = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.filesOpened() }
        }
    }

    /// The iPhone is unlocked, so the files can be opened. After a start while it was locked
    /// they're read now, and what changed here meanwhile (a partner's update, say) is merged
    /// into what was saved; otherwise a save that failed while it was locked is done again.
    /// Does nothing when neither applies.
    func filesOpened() {
        guard !filesRead || spacesUnsaved || boardsUnsaved,
              UIApplication.shared.isProtectedDataAvailable else { return }
        guard !filesRead else {
            if spacesUnsaved { saveSpaces() }
            if boardsUnsaved { saveBoards() }
            return
        }
        var allSpaces = Self.load([String: TogetherSpace].self, "together.json") ?? [:]
        var allBoards = Self.load([String: Whiteboard].self, "whiteboards.json") ?? [:]
        for id in forgotten { allSpaces[id] = nil; allBoards[id] = nil }
        forgotten = []
        for (id, mine) in spaces {
            var s = allSpaces[id] ?? TogetherSpace()
            s.merge(mine)
            allSpaces[id] = s
            // What was saved has something the copy in memory lacks: send it, as `mergeRemote` would.
            if s != mine { schedule(id, space: true) }
        }
        for (id, mine) in boards {
            var b = allBoards[id] ?? Whiteboard()
            b.merge(mine)
            allBoards[id] = b
            if b != mine { schedule(id, board: true) }
        }
        spaces = allSpaces
        boards = allBoards
        filesRead = true
        saveSpaces()
        saveBoards()
        onFilesRead?()
    }

    func space(_ bondID: String?) -> TogetherSpace { bondID.flatMap { spaces[$0] } ?? TogetherSpace() }
    func board(_ bondID: String?) -> Whiteboard { bondID.flatMap { boards[$0] } ?? Whiteboard() }

    /// What changed, per bond, for the partner's notification ("added a to-do").
    private var notes: [String: [String]] = [:]

    /// Changes the space for `bondID` here, and sends it. `note` (e.g. "added a to-do ✅")
    /// becomes a notification on the partner's phone.
    func edit(_ bondID: String?, note: String? = nil, _ change: (inout TogetherSpace) -> Void) {
        guard let bondID else { return }
        var s = space(bondID)
        change(&s)
        guard s != spaces[bondID] else { return }
        spaces[bondID] = s
        saveSpaces()
        if let note { notes[bondID, default: []].append(note) }
        schedule(bondID, space: true)
    }

    /// The notes collected since the last send for `bondID`, cleared.
    func takeNotes(_ bondID: String) -> [String] {
        defer { notes[bondID] = nil }
        return notes[bondID] ?? []
    }

    func editBoard(_ bondID: String?, _ change: (inout Whiteboard) -> Void) {
        guard let bondID else { return }
        var b = board(bondID)
        change(&b)
        guard b != boards[bondID] else { return }
        boards[bondID] = b
        saveBoards()
        schedule(bondID, board: true)
    }

    /// Forgets the space and whiteboard shared with a partner (after unbonding).
    func remove(_ bondID: String) {
        if !filesRead { forgotten.insert(bondID) }
        guard spaces[bondID] != nil || boards[bondID] != nil else { return }
        spaces[bondID] = nil
        boards[bondID] = nil
        saveSpaces()
        saveBoards()
    }

    /// Merges the partner's copies in. Returns true when something here changed.
    @discardableResult
    func mergeRemote(space remote: TogetherSpace?, board remoteBoard: Whiteboard?, bondID: String) -> Bool {
        var changed = false
        if let remote {
            var s = space(bondID)
            s.merge(remote)
            if s != spaces[bondID] { spaces[bondID] = s; saveSpaces(); changed = true }
            // If ours has something theirs lacks, send ours back so both end up the same.
            if s != remote { schedule(bondID, space: true) }
        }
        if let remoteBoard {
            var b = board(bondID)
            b.merge(remoteBoard)
            if b != boards[bondID] { boards[bondID] = b; saveBoards(); changed = true }
            if b != remoteBoard { schedule(bondID, board: true) }
        }
        return changed
    }

    // MARK: Unsent

    /// What didn't reach iCloud (no signal, say), per bond, to be tried again. Kept in memory
    /// only: it's there as long as the app runs.
    private var unsent: [String: (space: Bool, board: Bool)] = [:]

    var hasUnsent: Bool { !unsent.isEmpty }

    /// Remembers that the space and/or the board for `bondID` still has to go up.
    func markUnsent(_ bondID: String, space: Bool, board: Bool) {
        guard space || board else { return }
        let u = unsent[bondID] ?? (false, false)
        unsent[bondID] = (u.space || space, u.board || board)
    }

    /// Everything waiting to be sent again, cleared: whoever takes it marks what fails again.
    func takeUnsent() -> [String: (space: Bool, board: Bool)] {
        defer { unsent = [:] }
        return unsent
    }

    private func schedule(_ bondID: String, space: Bool = false, board: Bool = false) {
        let p = pending[bondID] ?? (false, false)
        pending[bondID] = (p.space || space, p.board || board)
        flush?.cancel()
        flush = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard let self, !Task.isCancelled else { return }
            let all = self.pending
            self.pending = [:]
            for (id, what) in all { self.onLocalChange?(id, what.space, what.board) }
        }
    }

    // MARK: Files

    private static var folder: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Together", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func load<T: Decodable>(_ type: T.Type, _ name: String) -> T? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    /// Saves the spaces: never before the files were read, and a save that fails is remembered.
    private func saveSpaces() {
        guard filesRead else { return }
        spacesUnsaved = !Self.save(spaces, "together.json")
    }

    private func saveBoards() {
        guard filesRead else { return }
        boardsUnsaved = !Self.save(boards, "whiteboards.json")
    }

    /// True when the file was written (it can't be while the iPhone is locked).
    private static func save<T: Encodable>(_ value: T, _ name: String) -> Bool {
        guard let data = try? JSONEncoder().encode(value) else { return false }
        do {
            try data.write(to: folder.appendingPathComponent(name), options: [.atomic, .completeFileProtection])
            return true
        } catch {
            return false
        }
    }
}

extension AppModel {
    /// "A" if this phone created the bond with `bondID`, else "B".
    func myRole(_ bondID: String?) -> String {
        partners.first { $0.id == bondID }?.bond.isOwner == false ? "B" : "A"
    }

    /// Hooks the Us store up to iCloud. Called once at start.
    func startTogetherSync() {
        together.onLocalChange = { [weak self] bondID, space, board in
            Task { await self?.uploadTogether(bondID, space: space, board: board) }
        }
        // Started with the iPhone locked: the reminders are built once the saved spaces are read.
        together.onFilesRead = { [weak self] in
            Task { @MainActor in self?.scheduleDateReminders(); self?.scheduleStandReminders() }
        }
        scheduleDateReminders()
    }

    /// Sends the Us changes whose upload failed earlier (no signal, say) once more; whatever
    /// fails again stays unsent for the next time. Called at the end of every refresh, so it
    /// returns at once when nothing is waiting.
    func retryUnsentTogether() async {
        // Also the moment to read the saved files, should the unlock notice have been missed.
        together.filesOpened()
        guard together.hasUnsent else { return }
        for (bondID, what) in together.takeUnsent() {
            await uploadTogether(bondID, space: what.space, board: what.board, retry: true)
        }
    }

    private func uploadTogether(_ bondID: String, space: Bool, board: Bool, retry: Bool = false) async {
        guard let partner = cloudPartners.first(where: { $0.id == bondID }) else { return }
        // What still has to go up: when a send fails, that part is kept as unsent and tried
        // again (`retryUnsentTogether`), so a change made with no signal isn't left behind.
        var spaceLeft = space, boardLeft = board
        do {
            if space { try await relay.sendSpace(together.space(bondID), bond: partner.bond); spaceLeft = false }
            if board { try await relay.sendBoard(together.board(bondID), bond: partner.bond); boardLeft = false }
            // A visible notification for what changed (it also wakes their app to sync);
            // otherwise just a silent nudge. The notes are taken only now that it has gone up,
            // so a failed try doesn't lose them.
            let notes = together.takeNotes(bondID)
            if let last = notes.last {
                await notifyPartner(bondID, notes.count > 1 ? "\(last) and \(notes.count - 1) more update\(notes.count == 2 ? "" : "s")" : last)
            } else if let token = partnerPushTokens[bondID], !token.isEmpty {
                await APNsClient.shared.sendBackground(toDeviceToken: token, extra: ["bl": BondCrypto.locator(forCode: bondID), "us": 1])
            }
        } catch {
            together.markUnsent(bondID, space: spaceLeft, board: boardLeft)
            // Logged the first time only, not at every try while there's no signal.
            if !retry { NetLog.shared.log(.fail, "iCloud: Us space not sent", error.localizedDescription) }
        }
        // The reminders were rebuilt at the first try; another try changes nothing here.
        if space, !retry { scheduleDateReminders() }
    }

    /// A notification on the partner's phone: "Sam added a to-do ✅". Never the content of
    /// notes or chat — just what kind of thing changed.
    func notifyPartner(_ bondID: String?, _ text: String) async {
        guard let bondID else { return }
        let me = store.profile.name.isEmpty ? "Your partner" : store.profile.name
        let group = NotificationKind.us(for: text).pushGroup ?? "u.other"
        await pushPartner(bondID: bondID, title: "Us", body: "\(me) \(text)", group: group, sound: "default")
    }

    /// Battleship: this phone answers the partner's shots at our fleet (which only this phone
    /// knows), and reveals the fleet once the game is over.
    func answerBattleship(_ bondID: String?) {
        guard let bondID, let game = together.space(bondID).battleship,
              let fleet = BattleshipGame.loadFleet(game.id) else { return }
        let me = myRole(bondID), them = me == "A" ? "B" : "A"
        let pending = game.unanswered(against: me)
        guard !pending.isEmpty else { return }
        var hit = Set(game.results(for: them).filter { $0.value != "m" }.keys)
        var answers: [(Int, String)] = []
        for cell in pending {
            let a = BattleshipGame.answer(cell, fleet: fleet, alreadyHit: hit)
            if a != "m" { hit.insert(cell) }
            answers.append((cell, a))
        }
        let last = answers.last?.1 ?? "m"
        let note = last == "m" ? "'s waters: 🌊 miss" : last.hasPrefix("s") ? "'s ship sank 💥🚢" : "'s ship was hit 💥"
        together.edit(bondID, note: note) { s in
            for (cell, a) in answers { s.battleship?.add("res:\(them):\(cell):\(a)") }
            if s.battleship?.winner != nil {
                s.battleship?.add("fleet:\(me):" + fleet.flatMap { $0 }.map(String.init).joined(separator: ","))
            }
        }
    }

    /// Merges what the partner's phone sent (called from the iCloud poll).
    func receiveTogether(space: TogetherSpace?, board: Whiteboard?, bondID: String) {
        guard space != nil || board != nil else { return }
        if together.mergeRemote(space: space, board: board, bondID: bondID), space != nil { scheduleDateReminders() }
        if space?.battleship != nil { answerBattleship(bondID) }
        if space != nil, Feature.stand.isOn {
            // Where we stand: open wishes you both hid, and keep group items the same everywhere.
            matchStandWishes(bondID)
            syncStandGroups()
        }
    }

    /// Local reminders for every special date with every partner: on the day at 9:00 and
    /// (if set) some days before. Rebuilt whenever the dates change.
    func scheduleDateReminders() {
        // Started with the iPhone locked: the saved spaces aren't read yet, and building from
        // nothing would remove every reminder. They're built once the files are read.
        guard together.filesRead else { return }
        let center = UNUserNotificationCenter.current()
        let names = Dictionary(partners.map { ($0.id, $0.displayName) }, uniquingKeysWith: { a, _ in a })
        var requests: [UNNotificationRequest] = []
        for (bondID, space) in together.spaces {
            let name = names[bondID] ?? "your partner"
            for d in space.dates where !d.deleted && NotificationKind.dates.isOn {
                let next = d.next()
                let ordinal = d.ordinalText().map { " — \($0)" } ?? ""
                func add(daysBefore: Int) {
                    guard let day = Calendar.current.date(byAdding: .day, value: -daysBefore, to: next) else { return }
                    var c = Calendar.current.dateComponents([.year, .month, .day], from: day)
                    c.hour = 9
                    guard let fire = Calendar.current.date(from: c), fire > Date() else { return }
                    let content = UNMutableNotificationContent()
                    content.title = daysBefore == 0 ? "Today: \(d.title)" : "\(d.title) in \(daysBefore) day\(daysBefore == 1 ? "" : "s")"
                    content.body = (daysBefore == 0 ? "\(d.kind == .birthday ? "🎂" : "💞") A special day with \(name)" : "Coming up with \(name)") + ordinal
                    content.sound = .default
                    requests.append(UNNotificationRequest(identifier: "date-\(d.id)-\(daysBefore)", content: content,
                                                          trigger: UNCalendarNotificationTrigger(dateMatching: c, repeats: false)))
                }
                add(daysBefore: 0)
                if d.remindDaysBefore > 0 { add(daysBefore: d.remindDaysBefore) }
            }
        }
        // R.A.D.A.R. check-ins: the day before and on the day, at 9:00.
        for (bondID, space) in together.spaces {
            guard Feature.radar.isOn, NotificationKind.radar.isOn, let next = space.radarNext else { continue }
            let name = names[bondID] ?? "your partner"
            for before in [1, 0] {
                guard let day = Calendar.current.date(byAdding: .day, value: -before, to: next) else { continue }
                var c = Calendar.current.dateComponents([.year, .month, .day], from: day)
                c.hour = 9
                guard let fire = Calendar.current.date(from: c), fire > Date() else { continue }
                let content = UNMutableNotificationContent()
                content.title = before == 0 ? "📡 R.A.D.A.R. with \(name) today" : "📡 R.A.D.A.R. with \(name) tomorrow"
                content.body = "Add anything you want to talk about to the agenda."
                content.sound = .default
                requests.append(UNNotificationRequest(identifier: "date-radar-\(bondID)-\(before)", content: content,
                                                      trigger: UNCalendarNotificationTrigger(dateMatching: c, repeats: false)))
            }
        }
        center.getPendingNotificationRequests { old in
            center.removePendingNotificationRequests(withIdentifiers: old.map(\.identifier).filter { $0.hasPrefix("date-") })
            requests.prefix(60).forEach { center.add($0) }
        }
        scheduleStandReminders()
    }
}

// MARK: - Profiles

extension AppModel {
    /// Once: what you'd added about yourself under each partner's What we like moves into your
    /// profile, which every partner sees.
    func migrateLikesToProfile() {
        let key = "LikesMovedToProfile"
        guard !UserDefaults.standard.bool(forKey: key), !cloudPartners.isEmpty else { return }
        var about = store.profile.about ?? AboutMe()
        for p in cloudPartners {
            let me = myRole(p.id)
            for like in together.space(p.id).likes where !like.deleted && like.owner == me
                && !about.items.contains(where: { $0.label.lowercased() == like.label.lowercased() }) {
                about.items.append(AboutMe.AboutItem(label: like.label, value: like.value))
            }
        }
        if !about.isEmpty { store.profile.about = about }
        UserDefaults.standard.set(true, forKey: key)
    }

    /// A partner's profile: what they share about themselves, or (from an older build) what
    /// they'd added under What we like.
    func partnerAbout(_ bondID: String) -> AboutMe? {
        if let about = store.partnerAbout[bondID], !about.isEmpty { return about }
        let them = myRole(bondID) == "A" ? "B" : "A"
        let items = together.space(bondID).likes.filter { !$0.deleted && $0.owner == them }
            .map { AboutMe.AboutItem(label: $0.label, value: $0.value) }
        return items.isEmpty ? nil : AboutMe(items: items)
    }
}
