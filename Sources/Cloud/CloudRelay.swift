import CloudKit
import CryptoKit
import Foundation

/// Connects two phones through iCloud with ONE link — no CloudKit sharing, no accept step.
/// A bond is a short random **code**; the invite link carries it.
///
/// Private between the two people: the code never goes to iCloud. The phones derive from it
/// (BondCrypto) an opaque **locator** that names the bond's records and a separate AES-GCM key
/// that seals every payload — so iCloud holds only meaningless IDs and ciphertext, and only the
/// two people with the link can read anything. Records can be read only by signed-in iCloud
/// users who know their exact names, and written only by their creator.
///
/// No queries (so no indexes) and no subscriptions: each phone works out the other's record
/// names from the locator and its role — A created the invite, B joined it — and fetches them
/// by name. The partner's phone is woken by a direct APNs push (APNsClient).
///
/// Records per bond (L = locator, R = A or B; each phone only ever writes its own R):
///   Bond       L-bond        the inviter's name + iCloud id (written once by A)
///   Profile    L-R-pf        name, colour, push token, photo hash
///   Photo      L-R-ph        profile photo
///   Presence   L-R-pr        online, location
///   Heartbeat  L-R-hb        latest heartbeat
///   Cursor     L-R-cur       newest touch and message numbers
///   Touch      L-R-t-<n>     touch ring, slot n = number % 50
///   Message    L-R-m-<n>     chat ring, slot n = number % 50
///   Profile    L-R-sx        the shared "Us" space (dates, likes, to-dos, notes, chess)
///   Profile    L-R-wb        the shared whiteboard
/// (The Us records reuse the Profile type — it only holds sealed bytes — so no schema change.)
/// The schema (cloudkit.ckdb) gives every type one encrypted BYTES field, `payload`.
///
/// The same records can live in Firebase instead (FirebaseStore), so a partner on Android can
/// bond with an iPhone: once Firebase is set up in the build, every new bond goes there, and a
/// code is looked up in both places when joining. Existing iCloud bonds stay on iCloud.
actor CloudRelay {
    static let ringSize = 50

    struct RelayEvents {
        var touches: [TouchMessage] = []
        var messages: [ChatMessage] = []
        var latestBPM: Int?
        var latestBPMAt: Date?
        /// The partner's latest status snapshot (online, location, speed, batteries, bracelet).
        var presence: PresenceInfo?
        var partnerName: String?
        var partnerColorRGB: Int?
        var partnerPhoto: Data?
        var partnerPushToken: String?
        /// The highest number of *our* touches the partner's phone has received ("Seen").
        var partnerSeenTouch: Int?
        /// The same for our chat messages (read receipts).
        var partnerSeenMessage: Int?
        /// The partner's copy of the shared Touch Language, when their profile changed.
        var partnerMeanings: [TouchMeaning]?
        /// The partner's shared profile, when their profile changed.
        var partnerAbout: AboutMe?
        /// Where we stand: the partner's person id and the hashes of their partners' ids,
        /// when their profile changed (see StandPeople).
        var partnerPersonID: String?
        var partnerLinks: [String]?
        /// The partner's copy of the Us space and whiteboard, when they changed.
        var space: TogetherSpace?
        var board: Whiteboard?
    }

    /// The record kinds, each its own CloudKit record type.
    private enum Kind: String {
        case bond = "Bond", profile = "Profile", photo = "Photo", presence = "Presence"
        case heartbeat = "Heartbeat", cursor = "Cursor", touch = "Touch", message = "Message"
    }

    private let containerIdentifier: String
    /// Made on first use, not at launch: demo mode (an unsigned simulator build with no iCloud
    /// entitlement) never touches iCloud, and creating the container there stops the app.
    private lazy var container = CKContainer(identifier: containerIdentifier)
    private var db: CKDatabase {
        get throws {
            if Self.offline { throw CKError(.notAuthenticated) }
            return container.publicCloudDatabase
        }
    }
    /// Demo mode (screenshots in the unsigned simulator build) never talks to iCloud.
    private static let offline = ProcessInfo.processInfo.arguments.contains("-demo")
    /// Change tag last seen per record, so an unchanged heartbeat/profile isn't re-reported.
    private var seenTags: [String: String] = [:]
    /// Photo hash last downloaded / uploaded per bond, so the photo moves only when it changes.
    private var seenPhotoHash: [String: String] = [:]
    private var writtenPhotoHash: [String: String] = [:]
    /// Sends run one after another so an event is always written before the cursor announcing it.
    private var sendTail: Task<Void, Never>?
    private var lastLoggedError = ""

    init(containerIdentifier: String = AppConfig.cloudContainerID) {
        self.containerIdentifier = containerIdentifier
    }

    private func log(_ kind: NetLog.Entry.Kind, _ title: String, _ detail: String = "") {
        NetLog.shared.record(kind, title, detail)
    }

    private static func detail(_ error: Error) -> String {
        guard let ck = error as? CKError else { return error.localizedDescription }
        return "CKError.\(ck.code.rawValue) — \(ck.localizedDescription)"
    }

    // MARK: - Account

    func currentUserID() async throws -> String {
        if !Self.offline, let id = try? await container.userRecordID().recordName { return id }
        // No iCloud: Firebase bonds still work, so use a stable ID kept on this phone.
        guard FirebaseStore.isConfigured else { throw CKError(.notAuthenticated) }
        if let id = UserDefaults.standard.string(forKey: "relay.localUserID") { return id }
        let id = UUID().uuidString
        UserDefaults.standard.set(id, forKey: "relay.localUserID")
        return id
    }

    /// Why pairing can't happen right now, or nil. Without iCloud, pairing still works over Firebase.
    func pairingBlockedMessage() async -> String? {
        let msg = await accountStatusMessage()
        return FirebaseStore.isConfigured ? nil : msg
    }

    func accountStatusMessage() async -> String? {
        let status = Self.offline ? .couldNotDetermine : ((try? await container.accountStatus()) ?? .couldNotDetermine)
        switch status {
        case .available: return nil
        case .noAccount:
            return "You're not signed into iCloud on this iPhone. Open the Settings app, tap \"Sign in to your iPhone\" at the top, sign in with your Apple ID, and turn on iCloud Drive — then come back and pairing, photos and your heartbeat will work. (Apps can't open the iCloud sign-in for you.)"
        case .restricted:
            return "iCloud is restricted on this iPhone (Screen Time or a configuration profile). Allow iCloud to pair over it."
        case .temporarilyUnavailable:
            return "iCloud is temporarily unavailable. Give it a moment and try again."
        default:
            return "Can't reach iCloud. Check your internet connection and that you're signed into iCloud."
        }
    }

    // MARK: - Codes & links

    /// The invite link; `via=fb` marks a Firebase bond (Android phones open the same link).
    static func inviteURL(for code: String) -> URL {
        URL(string: "bondtouchbeyond://join?code=\(code)" + (usesFirebase(code) ? "&via=fb" : ""))!
    }

    static func code(fromURL url: URL) -> String? {
        guard url.scheme == "bondtouchbeyond", url.host == "join",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let code = items.first(where: { $0.name == "code" })?.value, !code.isEmpty else { return nil }
        return normalize(code)
    }

    static func normalize(_ code: String) -> String {
        code.uppercased().filter { !$0.isWhitespace && $0 != "-" }
    }

    private static func newCode() -> String {
        let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")   // no O/0/I/1
        return String((0..<8).map { _ in alphabet.randomElement()! })
    }

    // MARK: - Record names (opaque: derived from the code, never the code itself)

    private struct Ref {
        let id: CKRecord.ID
        let kind: Kind
        let code: String
    }

    // MARK: - Which store a bond uses

    private static let firebaseCodesKey = "relay.firebaseCodes"

    /// Whether this bond's records are in Firebase (else iCloud).
    static func usesFirebase(_ code: String) -> Bool {
        Set(UserDefaults.standard.stringArray(forKey: firebaseCodesKey) ?? []).contains(code.uppercased())
    }

    private static func setFirebase(_ code: String, _ on: Bool) {
        var codes = Set(UserDefaults.standard.stringArray(forKey: firebaseCodesKey) ?? [])
        if on { codes.insert(code.uppercased()) } else { codes.remove(code.uppercased()) }
        UserDefaults.standard.set(Array(codes), forKey: firebaseCodesKey)
    }

    /// Change tags of Firebase records (their server time), standing in for CloudKit's.
    private var firebaseTags: [String: String] = [:]
    /// Firebase: the partner's record counters already fetched (by record name).
    private var seenRevs: [String: Int] = [:]

    private static func role(_ isOwner: Bool) -> String { isOwner ? "A" : "B" }

    private func ref(_ code: String, _ suffix: String, _ kind: Kind) -> Ref {
        Ref(id: CKRecord.ID(recordName: "\(BondCrypto.locator(forCode: code))-\(suffix)"), kind: kind, code: code)
    }
    private func bondRef(_ code: String) -> Ref { ref(code, "bond", .bond) }
    /// One of this phone's records in `bond`.
    private func mine(_ bond: Bond, _ what: String, _ kind: Kind) -> Ref {
        ref(bond.id, "\(Self.role(bond.isOwner))-\(what)", kind)
    }
    /// One of the partner's records in `bond`.
    private func theirs(_ bond: Bond, _ what: String, _ kind: Kind) -> Ref {
        ref(bond.id, "\(Self.role(!bond.isOwner))-\(what)", kind)
    }
    private func slot(_ seq: Int) -> Int { seq % Self.ringSize }

    // MARK: - Low-level read / write

    private func seal<T: Encodable>(_ value: T, _ code: String) throws -> Data {
        guard let data = BondCrypto.seal(value, code: code) else { throw CloudRelayError.crypto }
        return data
    }

    private func open<T: Decodable>(_ type: T.Type, _ record: CKRecord?, _ code: String) -> T? {
        guard let data = record?["payload"] as? Data else { return nil }
        return BondCrypto.open(type, from: data, code: code)
    }

    /// Creates or overwrites one record. Throws the record's own error — `modifyRecords`
    /// reports per-record failures (schema, permissions) in its results, not by throwing.
    private func put(_ ref: Ref, _ payload: Data) async throws {
        if Self.usesFirebase(ref.code) {
            try await FirebaseStore.shared.put(ref.id.recordName, payload)
            return
        }
        let record = CKRecord(recordType: ref.kind.rawValue, recordID: ref.id)
        record["payload"] = payload as CKRecordValue
        let result = try await db.modifyRecords(saving: [record], deleting: [], savePolicy: .allKeys, atomically: false)
        if case .failure(let error) = result.saveResults[ref.id] { throw error }
    }

    /// Fetches records by name; ones that don't exist yet are simply absent from the result.
    private func get(_ refs: [Ref]) async throws -> [CKRecord.ID: CKRecord] {
        guard !refs.isEmpty else { return [:] }
        let inFirebase = refs.filter { Self.usesFirebase($0.code) }
        guard inFirebase.isEmpty else {
            var out = try await getCloud(refs.filter { !Self.usesFirebase($0.code) })
            do {
                let found = try await FirebaseStore.shared.get(inFirebase.map(\.id.recordName))
                for ref in inFirebase {
                    guard let rec = found[ref.id.recordName] else { continue }
                    // A local record carrying the payload, so the rest of the relay reads it as usual.
                    let record = CKRecord(recordType: ref.kind.rawValue, recordID: ref.id)
                    record["payload"] = rec.payload as CKRecordValue
                    firebaseTags[ref.id.recordName] = rec.tag
                    out[ref.id] = record
                }
            } catch {
                logOnce("Firebase read failed", error)
                throw error
            }
            return out
        }
        return try await getCloud(refs)
    }

    private func getCloud(_ refs: [Ref]) async throws -> [CKRecord.ID: CKRecord] {
        guard !refs.isEmpty else { return [:] }
        do {
            let results = try await db.records(for: refs.map(\.id))
            var out: [CKRecord.ID: CKRecord] = [:]
            for (rid, result) in results {
                switch result {
                case .success(let record): out[rid] = record
                case .failure(let error):
                    if (error as? CKError)?.code != .unknownItem { logOnce("iCloud read failed", error) }
                }
            }
            return out
        } catch {
            logOnce("iCloud read failed", error)
            throw error
        }
    }

    /// Logs an error once until a different one occurs (the poll runs every few seconds).
    private func logOnce(_ title: String, _ error: Error) {
        let text = Self.detail(error)
        guard text != lastLoggedError else { return }
        lastLoggedError = text
        log(.fail, title, text)
    }

    /// True the first time a record's current version is seen (by change tag).
    private func isNew(_ record: CKRecord) -> Bool {
        let name = record.recordID.recordName
        let tag = record.recordChangeTag ?? firebaseTags[name] ?? ""
        if seenTags[name] == tag { return false }
        seenTags[name] = tag
        return true
    }

    // MARK: - Create & join

    /// Creates a bond under a fresh code and returns it with its invite link. Also publishes
    /// this phone's profile right away, so the partner sees the inviter's name and push token
    /// the moment they join.
    func createBond(displayName: String, myUserID: String, colorRGB: Int, pushToken: String) async throws -> (Bond, URL) {
        var code = Self.newCode()
        // New bonds go to Firebase when it's set up, so partners on Android can join too.
        let firebase = FirebaseStore.isConfigured
        Self.setFirebase(code, firebase)
        if let found = try? await get([bondRef(code)]), !found.isEmpty {
            Self.setFirebase(code, false)
            code = Self.newCode()
            Self.setFirebase(code, firebase)
        }
        log(.send, firebase ? "Firebase: creating bond" : "iCloud: creating bond")
        let bond = Bond(id: code, partnerName: "Pending…", isOwner: true, pending: true)
        do {
            try await put(bondRef(code), seal(BondPayload(name: displayName, ownerID: myUserID), code))
            try await put(mine(bond, "pf", .profile), seal(ProfilePayload(name: displayName, colorRGB: colorRGB,
                                                                          pushToken: pushToken, photoHash: nil), code))
            try await announce("pf", bond)
        } catch {
            log(.fail, "iCloud: couldn't create bond", Self.detail(error))
            throw error
        }
        log(.ok, "iCloud: bond created, invite ready")
        return (bond, Self.inviteURL(for: code))
    }

    /// Joins a bond by code as its second person (B). Writes this phone's profile straight
    /// away — that's how the inviter's phone learns we joined.
    func joinBond(code rawCode: String, displayName: String, colorRGB: Int, pushToken: String) async throws -> Bond {
        let code = Self.normalize(rawCode)
        log(.send, "Joining bond")
        // The code may be a Firebase bond (made on Android, or by a newer iPhone build) or an
        // iCloud one: look in Firebase first when it's set up, then iCloud.
        var info: BondPayload?
        var lastError: Error?
        for firebase in (FirebaseStore.isConfigured ? [true, false] : [false]) {
            Self.setFirebase(code, firebase)
            do {
                let found = try await get([bondRef(code)])
                if let payload = open(BondPayload.self, found[bondRef(code).id], code) { info = payload; break }
            } catch {
                lastError = error
            }
        }
        guard let info else {
            Self.setFirebase(code, false)
            if let lastError {
                log(.fail, "Couldn't look up the code", Self.detail(lastError))
                throw lastError
            }
            log(.fail, "No bond with that code")
            throw CloudRelayError.bondNotFound
        }
        let bond = Bond(id: code, partnerName: info.name, isOwner: false)
        do {
            try await put(mine(bond, "pf", .profile), seal(ProfilePayload(name: displayName, colorRGB: colorRGB,
                                                                          pushToken: pushToken, photoHash: nil), code))
            try await announce("pf", bond)
        } catch {
            log(.fail, "iCloud: couldn't join bond", Self.detail(error))
            throw error
        }
        log(.ok, "iCloud: joined bond", "with \(info.name)")
        return bond
    }

    /// Loads the bonds this phone belongs to (`roles`: code → created it here). One that
    /// can't be reached right now is kept. One whose record iCloud didn't return is reported in
    /// `missing` (code → created here), never dropped here: the caller decides.
    func loadBonds(roles: [String: Bool]) async -> (bonds: [Bond], missing: [String: Bool]) {
        var bonds: [Bond] = []
        var missing: [String: Bool] = [:]
        for (code, isOwner) in roles {
            let probe = Bond(id: code, partnerName: "", isOwner: isOwner)
            let partnerProfile = theirs(probe, "pf", .profile)
            guard let found = try? await get([bondRef(code), partnerProfile]) else {
                bonds.append(Bond(id: code, partnerName: "Partner", isOwner: isOwner))
                continue
            }
            guard let info = open(BondPayload.self, found[bondRef(code).id], code) else {
                log(.fail, "iCloud: a bond's record wasn't returned")
                missing[code] = isOwner
                continue
            }
            let profile = open(ProfilePayload.self, found[partnerProfile.id], code)
            let name = profile?.name ?? (isOwner ? "Pending…" : info.name)
            bonds.append(Bond(id: code, partnerName: name, isOwner: isOwner, pending: isOwner && profile == nil))
        }
        return (bonds, missing)
    }

    /// The partner's name once they've joined an invite we created; nil while still pending.
    func joinedPartnerName(_ bond: Bond) async -> String? {
        let profile = theirs(bond, "pf", .profile)
        guard let found = try? await get([profile]) else { return nil }
        return open(ProfilePayload.self, found[profile.id], bond.id)?.name
    }

    func deleteBond(_ bond: Bond) async throws {
        var refs = [mine(bond, "pf", .profile), mine(bond, "ph", .photo), mine(bond, "pr", .presence),
                    mine(bond, "hb", .heartbeat), mine(bond, "cur", .cursor),
                    mine(bond, "sx", .profile), mine(bond, "wb", .profile)]
        refs += (0..<Self.ringSize).map { mine(bond, "t-\($0)", .touch) }
        refs += (0..<Self.ringSize).map { mine(bond, "m-\($0)", .message) }
        if bond.isOwner { refs.append(bondRef(bond.id)) }
        if Self.usesFirebase(bond.id) {
            await FirebaseStore.shared.delete(refs.map(\.id.recordName))
        } else {
            _ = try? await db.modifyRecords(saving: [], deleting: refs.map(\.id), savePolicy: .allKeys, atomically: false)
        }
        for key in [seqKey(bond.id, .touch), seqKey(bond.id, .message), seenKey(bond.id, .touch), seenKey(bond.id, .message)] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    // MARK: - Sending (encrypted)

    /// Sends a touch; returns its number in this phone's touch ring (for Seen).
    @discardableResult
    func sendTouch(_ touch: TouchMessage, bond: Bond) async throws -> Int {
        let body = TouchPayload(id: touch.id, sentAt: touch.sentAt, pattern: touch.pattern, generation: touch.generation,
                                colorRGB: touch.colorRGB, endColorRGB: touch.endColorRGB,
                                meaningLabel: touch.meaningLabel, meaningEmoji: touch.meaningEmoji,
                                heartbeatBPM: touch.heartbeatBPM, effect: touch.effect)
        return try await sendEvent(.touch, bond: bond) { (seq: Int) -> TouchPayload in var b = body; b.seq = seq; return b }
    }

    /// Sends a chat message; returns its number in this phone's message ring (read receipts).
    @discardableResult
    func sendChat(_ message: ChatMessage, bond: Bond) async throws -> Int {
        var image: Data?
        if message.kind == .image, let file = message.imageFile {
            image = ChatArchive.imageData(file)
        }
        let body = MessagePayload(id: message.id, sentAt: message.sentAt, kind: message.kind.rawValue,
                                  text: message.text, colorRGB: message.colorRGB, image: image,
                                  viewSeconds: message.viewSeconds)
        return try await sendEvent(.message, bond: bond) { (seq: Int) -> MessagePayload in var b = body; b.seq = seq; return b }
    }

    func sendHeartbeat(bpm: Int, bond: Bond, senderID: String) async throws {
        try await put(mine(bond, "hb", .heartbeat), seal(HeartbeatPayload(bpm: bpm, sentAt: Date()), bond.id))
        try await announce("hb", bond)
    }

    /// Writes this phone's full status snapshot for the partner (it replaces the previous one).
    func sendPresence(_ info: PresenceInfo, bond: Bond) async throws {
        var info = info
        info.sentAt = Date()
        try await put(mine(bond, "pr", .presence), seal(info, bond.id))
        try await announce("pr", bond)
    }

    func sendProfile(name: String, colorRGB: Int, photo: URL?, pushToken: String? = nil,
                     meanings: [TouchMeaning]? = nil, about: AboutMe? = nil, bond: Bond, senderID: String) async throws {
        let photoData = photo.flatMap { try? Data(contentsOf: $0) }
        let hash = photoData.map(Self.hash)
        if let photoData, let hash, writtenPhotoHash[bond.id] != hash {
            try await put(mine(bond, "ph", .photo), seal(PhotoPayload(data: photoData), bond.id))
            writtenPhotoHash[bond.id] = hash
        }
        try await put(mine(bond, "pf", .profile), seal(ProfilePayload(name: name, colorRGB: colorRGB,
                                                                      pushToken: pushToken, photoHash: hash,
                                                                      meanings: meanings, about: about), bond.id))
        try await announce("pf", bond)
    }

    /// This phone's copy of the Us space / whiteboard (the partner merges it into theirs).
    func sendSpace(_ space: TogetherSpace, bond: Bond) async throws {
        try await put(mine(bond, "sx", .profile), seal(space, bond.id))
        try await announce("sx", bond)
    }

    func sendBoard(_ board: Whiteboard, bond: Bond) async throws {
        try await put(mine(bond, "wb", .profile), seal(board, bond.id))
        try await announce("wb", bond)
    }

    // MARK: - Change counters (Firebase)

    /// Firebase's free plan allows 50 000 reads a day, so a Firebase bond's partner polls only
    /// the cursor: it carries a counter per record (`rev`), bumped on every write, and the
    /// partner fetches a record only when its counter moved. iCloud bonds read everything.
    private func revKey(_ code: String) -> String { "relay.rev.\(code)" }

    private func revs(_ code: String) -> [String: Int] {
        UserDefaults.standard.dictionary(forKey: revKey(code)) as? [String: Int] ?? [:]
    }

    /// After writing record `what`: bumps its counter and rewrites the cursor (Firebase only).
    private func announce(_ what: String, _ bond: Bond) async throws {
        guard Self.usesFirebase(bond.id) else { return }
        var r = revs(bond.id)
        r[what, default: 0] += 1
        UserDefaults.standard.set(r, forKey: revKey(bond.id))
        await loadCounters(bond)
        try await writeCursor(bond)
    }

    private static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Touch & message rings

    private func seqKey(_ code: String, _ kind: Kind) -> String { "relay.seq.\(kind.rawValue).\(code)" }
    private func seenKey(_ code: String, _ kind: Kind) -> String { "relay.seen.\(kind.rawValue).\(code)" }

    /// Writes one touch or message in order behind any send already in flight.
    private func sendEvent<P: Encodable>(_ kind: Kind, bond: Bond, _ make: @escaping (Int) -> P) async throws -> Int {
        let previous = sendTail
        let task = Task { () async throws -> Int in
            await previous?.value
            return try await self.writeEvent(kind, bond: bond, make)
        }
        sendTail = Task { _ = await task.result }
        return try await task.value
    }

    private func writeEvent<P: Encodable>(_ kind: Kind, bond: Bond, _ make: (Int) -> P) async throws -> Int {
        let seq = await nextSeq(kind, bond)
        let what = kind == .touch ? "t-\(slot(seq))" : "m-\(slot(seq))"
        // The event first, then the cursor that announces it — the partner never sees a
        // cursor pointing at an event that isn't there yet.
        try await put(mine(bond, what, kind), seal(make(seq), bond.id))
        try await writeCursor(bond)
        return seq
    }

    /// This phone's cursor: its newest numbers, plus how far it has received the partner's touches.
    private func writeCursor(_ bond: Bond) async throws {
        let cursor = CursorPayload(touch: UserDefaults.standard.integer(forKey: seqKey(bond.id, .touch)),
                                   message: UserDefaults.standard.integer(forKey: seqKey(bond.id, .message)),
                                   seenTouch: UserDefaults.standard.integer(forKey: seenKey(bond.id, .touch)),
                                   seenMessage: UserDefaults.standard.integer(forKey: seenKey(bond.id, .message)),
                                   rev: Self.usesFirebase(bond.id) ? revs(bond.id) : nil)
        try await put(mine(bond, "cur", .cursor), seal(cursor, bond.id))
    }

    /// Reserves this phone's next touch or message number in `bond`, continuing from the
    /// server after a reinstall so numbers are never reused.
    private func nextSeq(_ kind: Kind, _ bond: Bond) async -> Int {
        await loadCounters(bond)
        let key = seqKey(bond.id, kind)
        let next = UserDefaults.standard.integer(forKey: key) + 1
        UserDefaults.standard.set(next, forKey: key)
        return next
    }

    /// Makes sure this phone knows its own newest numbers (from the server after a reinstall),
    /// so a cursor it writes never rewinds them.
    private func loadCounters(_ bond: Bond) async {
        let touchKey = seqKey(bond.id, .touch), messageKey = seqKey(bond.id, .message)
        if UserDefaults.standard.object(forKey: touchKey) == nil || UserDefaults.standard.object(forKey: messageKey) == nil {
            let cursorRef = mine(bond, "cur", .cursor)
            let server = open(CursorPayload.self, (try? await get([cursorRef]))?[cursorRef.id], bond.id)
            if UserDefaults.standard.object(forKey: touchKey) == nil { UserDefaults.standard.set(server?.touch ?? 0, forKey: touchKey) }
            if UserDefaults.standard.object(forKey: messageKey) == nil { UserDefaults.standard.set(server?.message ?? 0, forKey: messageKey) }
        }
    }

    /// The slots between what we've seen and the partner's newest number (at most one ring).
    private func pendingRange(_ kind: Kind, code: String, newest: Int) -> ClosedRange<Int>? {
        let lastSeen = UserDefaults.standard.object(forKey: seenKey(code, kind)) as? Int ?? 0
        if newest < lastSeen { UserDefaults.standard.set(newest, forKey: seenKey(code, kind)) }   // they restarted
        guard newest > lastSeen else { return nil }
        return max(lastSeen + 1, newest - Self.ringSize + 1)...newest
    }

    // MARK: - Receiving (decrypt)

    /// Everything new from the partner since the last call: touches and chat from their rings,
    /// plus their heartbeat, presence and profile when those changed. One or two fetches by
    /// name — cheap enough to poll every few seconds.
    ///
    /// With `holdMessages` the chat ring is left alone: nothing of it is fetched and its
    /// cursor stays put, so the messages are still there for a later call. (While the iPhone
    /// is locked the chat file and its photos can't be written, so they wait on the server.)
    func fetchNewEvents(bond: Bond, myUserID: String, holdMessages: Bool = false) async throws -> RelayEvents {
        let code = bond.id
        var events = RelayEvents()
        let cursorRef = theirs(bond, "cur", .cursor), heartbeatRef = theirs(bond, "hb", .heartbeat)
        let presenceRef = theirs(bond, "pr", .presence), profileRef = theirs(bond, "pf", .profile)
        let spaceRef = theirs(bond, "sx", .profile), boardRef = theirs(bond, "wb", .profile)
        var found: [CKRecord.ID: CKRecord]
        if Self.usesFirebase(code) {
            // The cursor alone, then only the records whose counters moved since this launch
            // last fetched them.
            found = try await get([cursorRef])
            let rev = open(CursorPayload.self, found[cursorRef.id], code)?.rev
            let others = [("hb", heartbeatRef), ("pr", presenceRef), ("pf", profileRef), ("sx", spaceRef), ("wb", boardRef)]
            // Without counters (no cursor yet), read everything; with them, a record with no
            // counter hasn't been written.
            let changed = others.filter { entry in
                guard let rev else { return true }
                guard let n = rev[entry.0] else { return false }
                return seenRevs[entry.1.id.recordName] != n
            }
            if !changed.isEmpty {
                found.merge(try await get(changed.map(\.1))) { _, new in new }
            }
            for entry in changed { seenRevs[entry.1.id.recordName] = rev?[entry.0] }
        } else {
            found = try await get([cursorRef, heartbeatRef, presenceRef, profileRef, spaceRef, boardRef])
        }
        if let rec = found[spaceRef.id], isNew(rec) { events.space = open(TogetherSpace.self, rec, code) }
        if let rec = found[boardRef.id], isNew(rec) { events.board = open(Whiteboard.self, rec, code) }

        if let rec = found[heartbeatRef.id], isNew(rec), let p = open(HeartbeatPayload.self, rec, code) {
            events.latestBPM = p.bpm
            events.latestBPMAt = p.sentAt
        }
        events.presence = open(PresenceInfo.self, found[presenceRef.id], code)
        if let rec = found[profileRef.id], isNew(rec), let p = open(ProfilePayload.self, rec, code) {
            events.partnerName = p.name
            events.partnerColorRGB = p.colorRGB
            events.partnerPushToken = p.pushToken
            events.partnerMeanings = p.meanings
            events.partnerAbout = p.about
            events.partnerPersonID = p.personID
            events.partnerLinks = p.links
            let photoRef = theirs(bond, "ph", .photo)
            if let hash = p.photoHash, hash != seenPhotoHash[code],
               let photo = try? await get([photoRef]),
               let image = open(PhotoPayload.self, photo[photoRef.id], code) {
                events.partnerPhoto = image.data
                seenPhotoHash[code] = hash
            }
        }

        // The rings: fetch every slot between what we've seen and their newest numbers.
        let cursor = open(CursorPayload.self, found[cursorRef.id], code) ?? CursorPayload(touch: 0, message: 0)
        events.partnerSeenTouch = cursor.seenTouch
        events.partnerSeenMessage = cursor.seenMessage
        let touchRange = pendingRange(.touch, code: code, newest: cursor.touch)
        let messageRange = holdMessages ? nil : pendingRange(.message, code: code, newest: cursor.message)
        let touchRefs = touchRange.map { r in r.map { ($0, theirs(bond, "t-\(slot($0))", .touch)) } } ?? []
        let messageRefs = messageRange.map { r in r.map { ($0, theirs(bond, "m-\(slot($0))", .message)) } } ?? []
        if !touchRefs.isEmpty || !messageRefs.isEmpty {
            // If this read fails, what was read above still goes back: those records are already
            // marked as seen, so throwing here would drop them and no later call would bring them
            // back. The ring cursors stay where they were, so the next call fetches the same
            // touches and messages again.
            guard let records = try? await get(touchRefs.map(\.1) + messageRefs.map(\.1)) else { return events }
            let partnerID = "\(code)-\(Self.role(!bond.isOwner))"   // never equals our own id
            for (seq, r) in touchRefs {
                // A slot holding a different number was overwritten (> 50 behind) — skip it.
                guard let t = open(TouchPayload.self, records[r.id], code), t.seq == seq else { continue }
                events.touches.append(TouchMessage(id: t.id, bondID: code, senderID: partnerID, pattern: t.pattern,
                                                   generation: t.generation, colorRGB: t.colorRGB,
                                                   endColorRGB: t.endColorRGB, sentAt: t.sentAt,
                                                   meaningLabel: t.meaningLabel, meaningEmoji: t.meaningEmoji,
                                                   heartbeatBPM: t.heartbeatBPM, effect: t.effect))
            }
            for (seq, r) in messageRefs {
                guard let m = open(MessagePayload.self, records[r.id], code), m.seq == seq else { continue }
                let kind = ChatMessage.Kind(rawValue: m.kind) ?? .text
                var imageFile: String?
                if kind == .image, let img = m.image { imageFile = ChatArchive.saveImage(img) }
                events.messages.append(ChatMessage(id: m.id, bondID: code, senderID: partnerID, kind: kind,
                                                   text: m.text, colorRGB: m.colorRGB, sentAt: m.sentAt,
                                                   imageFile: imageFile, viewSeconds: m.viewSeconds))
            }
            if let touchRange { UserDefaults.standard.set(touchRange.upperBound, forKey: seenKey(code, .touch)) }
            if let messageRange { UserDefaults.standard.set(messageRange.upperBound, forKey: seenKey(code, .message)) }
            // Tell the partner their touches and messages arrived (their "Seen").
            if touchRange != nil || messageRange != nil {
                await loadCounters(bond)
                try? await writeCursor(bond)
            }
        }
        events.touches.sort { $0.sentAt < $1.sentAt }
        events.messages.sort { $0.sentAt < $1.sentAt }
        return events
    }
}

// Encrypted payload shapes (JSON, then AES-GCM sealed into `payload`).
private struct BondPayload: Codable { let name: String; let ownerID: String }
private struct ProfilePayload: Codable {
    let name: String; let colorRGB: Int; let pushToken: String?; let photoHash: String?
    /// The Touch Language this phone shares with the partner (optional: older builds).
    var meanings: [TouchMeaning]? = nil
    /// What this person shares about themselves (optional: older builds).
    var about: AboutMe? = nil
    /// Where we stand: this install's random person id and the hashes of its partners' person
    /// ids, so partners can tell when they're all bonded with each other (optional: older
    /// builds; only while Where we stand is on).
    var personID: String? = Feature.stand.isOn ? StandPeople.myID : nil
    var links: [String]? = Feature.stand.isOn ? StandPeople.myLinks : nil
}
private struct PhotoPayload: Codable { let data: Data }
/// A phone's status snapshot, shared (encrypted) with its partner and shown on their card.
/// Every field but `online` is optional so older and newer builds read each other's.
struct PresenceInfo: Codable, Equatable {
    var online: Bool
    /// Shared location (only while location sharing is on) and when that fix was taken.
    var lat: Double? = nil
    var lng: Double? = nil
    var locationAt: Date? = nil
    /// Speed in metres per second at `locationAt`, when known.
    var speed: Double? = nil
    /// Phone battery 0…1 and whether it's charging.
    var phoneBattery: Double? = nil
    var phoneCharging: Bool? = nil
    /// Whether the bracelet is connected (the partner then sends silent pushes), its battery
    /// percentage, and when it was last connected.
    var bracelet: Bool? = nil
    var braceletBattery: Int? = nil
    var braceletLastConnected: Date? = nil
    /// The Apple Watch is standing in for the bracelet (it plays touches itself), so the
    /// partner's pushes can stay quiet too.
    var watchStandIn: Bool? = nil
    /// The weather where this phone is (if it shares it): town, now, the next hours and days.
    var weather: WeatherInfo? = nil
    /// How they're feeling and their personal battery (if they share it).
    var mood: MoodShare? = nil
    /// Notification groups switched off on this phone (Settings → Notifications): the
    /// partner's phone sends those silently.
    var muted: [String]? = nil
    /// When this snapshot was written — the phone's last check-in.
    var sentAt = Date()
    /// Sharing switched off on purpose (Map → Share my location, Stress & mood → Share). Only
    /// then does the partner's phone forget the last location / mood it had; a snapshot that
    /// simply lacks them (no fix yet, Health locked) keeps the last report showing.
    var locationOff: Bool? = nil
    var moodOff: Bool? = nil

    /// This snapshot over the previous one: anything it doesn't carry stays as last reported
    /// (with that report's own time), unless the partner switched sharing off.
    func merged(over old: PresenceInfo?) -> PresenceInfo {
        guard let old else { return self }
        var out = self
        if out.lat == nil, locationOff != true {
            out.lat = old.lat; out.lng = old.lng; out.locationAt = old.locationAt; out.speed = old.speed
        }
        if moodOff != true {
            if out.mood == nil { out.mood = old.mood }
            else if var mood = out.mood {
                if (mood.series ?? []).isEmpty { mood.series = old.mood?.series }
                if (mood.heartRate ?? []).isEmpty { mood.heartRate = old.mood?.heartRate }
                out.mood = mood
            }
        }
        if out.weather == nil { out.weather = old.weather }
        if out.phoneBattery == nil { out.phoneBattery = old.phoneBattery; out.phoneCharging = old.phoneCharging }
        if out.braceletBattery == nil { out.braceletBattery = old.braceletBattery }
        if out.braceletLastConnected == nil { out.braceletLastConnected = old.braceletLastConnected }
        return out
    }
}

/// Each partner's last status, kept on this phone across launches, so their last report (and
/// its time) shows straight away rather than an empty card until the next one arrives.
enum PresenceCache {
    private static let key = "partnerPresence"

    static func load(_ bondID: String) -> PresenceInfo? { all()[bondID] }

    static func save(_ info: PresenceInfo, for bondID: String) {
        var map = all()
        map[bondID] = info
        if let data = try? JSONEncoder().encode(map) { UserDefaults.standard.set(data, forKey: key) }
    }

    private static func all() -> [String: PresenceInfo] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let map = try? JSONDecoder().decode([String: PresenceInfo].self, from: data) else { return [:] }
        return map
    }
}
private struct HeartbeatPayload: Codable { let bpm: Int; let sentAt: Date }
/// A phone's newest touch / message numbers, and the partner's touches it has received
/// (so the partner can mark theirs Seen; optional so older builds read it).
private struct CursorPayload: Codable {
    let touch: Int; let message: Int; var seenTouch: Int? = nil; var seenMessage: Int? = nil
    /// Firebase bonds: a change counter per record (hb, pr, pf, sx, wb).
    var rev: [String: Int]? = nil
}
private struct TouchPayload: Codable {
    var seq = 0
    let id: UUID
    let sentAt: Date
    let pattern: [Int]
    let generation: Int
    let colorRGB: Int
    let endColorRGB: Int
    /// The saved meaning it was sent as, so the partner sees the name over it.
    var meaningLabel: String? = nil
    var meaningEmoji: String? = nil
    /// Set when it's a heartbeat (the pattern is then the EKG).
    var heartbeatBPM: Int? = nil
    /// A light show ("rainbow"); older builds ignore it.
    var effect: String? = nil
}
private struct MessagePayload: Codable {
    var seq = 0
    let id: UUID
    let sentAt: Date
    let kind: String
    let text: String
    let colorRGB: Int
    let image: Data?
    /// A photo's view timer in seconds (nil: no limit).
    var viewSeconds: Int? = nil
}

enum CloudRelayError: LocalizedError {
    case bondNotFound
    case crypto
    var errorDescription: String? {
        switch self {
        case .bondNotFound: return "No bond with that code. Check it and try again."
        case .crypto: return "Couldn't encrypt the data for this bond."
        }
    }
}
