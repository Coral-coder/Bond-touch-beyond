import CloudKit
import Foundation
import UIKit
import UserNotifications

/// Chat runs over iCloud for every partner. A partner on the original Bond Touch app is
/// linked to an iCloud bond (invite them, or link one you already share) and chat with them
/// goes through it. History (with photos) is kept on this phone.
///
/// The original backend's own end-to-end chat (`BondChat`) can't be used: its key exchange
/// and photos live in Firebase Storage, which only the official app may access (App Check).
extension AppModel {
    // MARK: - Which iCloud bond carries chat for a partner

    /// The iCloud bond id used for chat with `partnerID`: the partner's own bond for an iCloud
    /// partner, or the linked bond for an original-app partner.
    func chatBondID(for partnerID: String?) -> String? {
        guard let id = partnerID, let partner = partners.first(where: { $0.id == id })
                ?? cloudPartners.first(where: { $0.id == id }) else { return nil }
        if !partner.bond.legacy { return partner.id }
        guard let linked = store.chatLinks[id],
              cloudPartners.contains(where: { $0.id == linked }) || cloudPending.contains(where: { $0.id == linked })
        else { return nil }
        return linked
    }

    private func chatBond(for partnerID: String?) -> Bond? {
        guard let id = chatBondID(for: partnerID) else { return nil }
        return cloudPartners.first { $0.id == id }?.bond ?? cloudPending.first { $0.id == id }
    }

    /// iCloud bonds linked to an original-app partner.
    var chatLinkedCloudIDs: Set<String> { Set(store.chatLinks.values) }

    /// Original-app partners who have joined you on iCloud (their linked iCloud bond is
    /// accepted). They sync through iCloud only.
    var migratedLegacyIDs: Set<String> {
        let accepted = Set(cloudPartners.map(\.id))
        return Set(store.chatLinks.filter { accepted.contains($0.value) }.keys)
    }

    /// Whether any partner still syncs through the original backend only. When none does,
    /// nothing (presence, location, profile) is sent there anymore.
    var hasOriginalOnlyPartners: Bool {
        let migrated = migratedLegacyIDs
        return legacyPartners.contains { !migrated.contains($0.id) }
    }

    /// The iCloud partner that replaces an original-app partner, if they've moved.
    func iCloudPartnerID(forLegacy id: String) -> String? {
        guard migratedLegacyIDs.contains(id) else { return nil }
        return store.chatLinks[id]
    }

    /// Links original-app partners to an iCloud partner with exactly the same name (when
    /// there's just one such), and moves the selection onto the iCloud partner once linked.
    func autoLinkPartners() {
        let linkedCloud = chatLinkedCloudIDs
        for legacy in legacyPartners where store.chatLinks[legacy.id] == nil {
            let name = legacy.displayName.trimmingCharacters(in: .whitespaces).lowercased()
            let matches = cloudPartners.filter {
                !linkedCloud.contains($0.id) && $0.displayName.trimmingCharacters(in: .whitespaces).lowercased() == name
            }
            if matches.count == 1, !name.isEmpty { store.chatLinks[legacy.id] = matches[0].id }
        }
        if let sel = selectedPartnerID, let moved = iCloudPartnerID(forLegacy: sel) {
            selectedPartnerID = moved
        }
        importMeaningsFromMovedPartners()
    }

    /// Once per partner who moved to iCloud: copy their Touch Language from the original
    /// backend into the local library, so nothing is lost.
    private func importMeaningsFromMovedPartners() {
        let key = "ImportedLegacyMeanings"
        var done = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
        for id in migratedLegacyIDs where !done.contains(id) {
            guard let list = legacyMeanings[id], let cloudID = store.chatLinks[id] else { continue }
            // Into the library shared with them on iCloud.
            var lib = cloudLibrary(cloudID)
            let existing = Set(lib.filter { $0.deleted != true }.map { $0.label.lowercased() })
            for m in list where !existing.contains(m.label.lowercased()) {
                var copy = m
                copy.serverID = nil
                copy.updatedAt = Date()
                lib.append(copy)
            }
            store.cloudMeanings[cloudID] = lib
            done.insert(id)
        }
        UserDefaults.standard.set(Array(done), forKey: key)
    }

    /// Creates an iCloud bond to invite an original-app partner to chat; it is linked to them
    /// right away and the invite link is offered (`pendingInviteURL`).
    func inviteToICloudChat(_ legacyID: String) async {
        // Replace an earlier, still-unaccepted invite rather than piling them up.
        if let old = store.chatLinks[legacyID], let pending = cloudPending.first(where: { $0.id == old }) {
            await removeBond(pending)
            store.chatLinks.removeValue(forKey: legacyID)
        }
        let before = Set(cloudPending.map(\.id))
        await createBond(forExistingPartner: true)
        if let new = cloudPending.first(where: { !before.contains($0.id) }) {
            store.chatLinks[legacyID] = new.id
        }
    }

    /// Links an existing iCloud partner as the chat channel for an original-app partner.
    func linkChat(_ legacyID: String, toCloudBond cloudID: String) {
        store.chatLinks[legacyID] = cloudID
    }

    func unlinkChat(_ legacyID: String) {
        store.chatLinks.removeValue(forKey: legacyID)
    }

    // MARK: - History

    /// Adds messages (deduplicated by id) and saves the history.
    func appendChat(_ messages: [ChatMessage], bondID: String) {
        var list = messagesByBond[bondID] ?? []
        let known = Set(list.map(\.id))
        // Private Space keeps 72 hours — don't bring back older ones a server re-sends.
        let fresh = messages.filter { !known.contains($0.id) && Date().timeIntervalSince($0.sentAt) < ChatArchive.lifetime }
        guard !fresh.isEmpty else { return }
        list += fresh
        list.sort { $0.sentAt < $1.sentAt }
        messagesByBond[bondID] = list
        ChatArchive.save(messagesByBond)
        // "me" is how this phone marks its own messages on the original backend.
        for m in fresh { noteContact(bondID: bondID, mine: m.senderID == myUserID || m.senderID == "me", at: m.sentAt) }
        if fresh.contains(where: { $0.senderID != myUserID && $0.senderID != ChatMessage.legacySelf
                                   && Date().timeIntervalSince($0.sentAt) < 5 * 60 }) {
            notifyBracelet(bondID: bondID)
            notifyChatLocally(bondID: bondID)
        }
    }

    /// A message picked up from iCloud (its push may not have come through): a notification
    /// that never shows what was said. Same id as the push's, so it's never doubled.
    private func notifyChatLocally(bondID: String) {
        guard UIApplication.shared.applicationState != .active, NotificationKind.chat.isOn else { return }
        let content = UNMutableNotificationContent()
        content.title = partners.first { $0.id == bondID }?.displayName ?? "Your partner"
        content.body = "New message in Private Space"
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        let id = "m-\(BondCrypto.locator(forCode: bondID).prefix(16))"
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }

    // MARK: - Bracelet notifications

    /// How the bracelet tells you about a new Private Space message, as the original:
    /// General — a quick triple buzz in the partner's colour; Secret — a rainbow sweep that
    /// only you know the meaning of; or off.
    enum BraceletNotify: String, CaseIterable { case off, general, secret }

    static var braceletNotify: BraceletNotify {
        BraceletNotify(rawValue: UserDefaults.standard.string(forKey: "braceletNotifyStyle") ?? "") ?? .general
    }

    /// At most one every 30 seconds; never during Do Not Disturb.
    private func notifyBracelet(bondID: String) {
        let style = Self.braceletNotify
        guard style != .off, !store.quiet() else { return }
        let key = "BraceletNotifiedAt"
        if let last = UserDefaults.standard.object(forKey: key) as? Date, Date().timeIntervalSince(last) < 30 { return }
        UserDefaults.standard.set(Date(), forKey: key)
        // The chat bond may be the iCloud link for an original-app partner: use whoever it is.
        let partner = partners.first { $0.id == bondID || chatBondID(for: $0.id) == bondID }
        _ = bracelet.play(Self.notification(style, colorRGB: partner?.colorRGB ?? store.profile.colorRGB),
                          holdIfOffline: false)
    }

    static func notification(_ style: BraceletNotify, colorRGB: Int) -> TouchMessage {
        switch style {
        case .secret:
            // A sweep along the whole bar, red → violet.
            let sweep = (0..<TouchPattern.positions).flatMap { p in [TouchPattern.sample([p]), TouchPattern.sample([p])] }
            return TouchMessage(senderID: "notification", pattern: sweep + sweep.reversed(), generation: 3,
                                colorRGB: 0xFF2A2A, endColorRGB: 0x8A2BE2)
        default:
            return TouchMessage(senderID: "notification", pattern: [90, 90, 90, 90, 90], generation: 2,
                                colorRGB: colorRGB)
        }
    }

    /// The id of our latest message the partner's phone has received, for a "Seen" under it.
    func lastSeenMessageID(for partnerID: String?) -> UUID? {
        guard let id = chatBondID(for: partnerID), let seen = partnerSeenMessage[id] else { return nil }
        return (messagesByBond[id] ?? []).last { ($0.ringSeq ?? .max) <= seen }?.id
    }

    /// Messages shown for a partner (their chat bond's history).
    func chatMessages(for partnerID: String?) -> [ChatMessage] {
        guard let id = chatBondID(for: partnerID) else { return [] }
        return messagesByBond[id] ?? []
    }

    // MARK: - Sending

    /// Sends a text message. Returns false only when it wasn't sent, with `statusLine` saying
    /// why, so the chat can show it (blank text has nothing to send and is not a failure).
    @discardableResult
    func sendChatText(_ text: String, toBondID: String? = nil) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        guard let bond = chatBond(for: toBondID ?? selectedPartnerID) else {
            statusLine = "Invite this partner to iCloud chat first."
            return false
        }
        let msg = ChatMessage(bondID: bond.id, senderID: myUserID, kind: .text, text: trimmed,
                              colorRGB: store.profile.colorRGB)
        do {
            var sent = msg
            sent.ringSeq = try await relay.sendChat(msg, bond: bond)
            appendChat([sent], bondID: bond.id)
            await pushChat(bond)
            return true
        } catch {
            statusLine = "Message failed: \(error.localizedDescription)"
            return false
        }
    }

    /// Sends a photo (JPEG, already sized by `ChatPhoto.prepare`), sealed end to end, with an
    /// optional view timer in seconds. Returns false when it wasn't sent, with `statusLine`
    /// saying why.
    @discardableResult
    func sendChatImage(_ jpeg: Data, viewSeconds: Int? = nil, toBondID: String? = nil) async -> Bool {
        guard let bond = chatBond(for: toBondID ?? selectedPartnerID) else {
            statusLine = "Invite this partner to iCloud chat first."
            return false
        }
        guard let file = ChatArchive.saveImage(jpeg) else { statusLine = "Couldn't save the photo."; return false }
        let msg = ChatMessage(bondID: bond.id, senderID: myUserID, kind: .image,
                              colorRGB: store.profile.colorRGB, imageFile: file,
                              viewSeconds: (viewSeconds ?? 0) > 0 ? viewSeconds : nil)
        do {
            var sent = msg
            sent.ringSeq = try await relay.sendChat(msg, bond: bond)
            appendChat([sent], bondID: bond.id)
            await pushChat(bond)
            return true
        } catch {
            ChatArchive.deleteImage(file)
            statusLine = "Photo failed: \(error.localizedDescription)"
            NetLog.shared.log(.fail, "Chat photo failed (\(jpeg.count / 1024) KB)", error.localizedDescription)
            return false
        }
    }

    // MARK: - Timed photos

    func chatMessage(_ id: UUID, bondID: String) -> ChatMessage? {
        messagesByBond[bondID]?.first { $0.id == id }
    }

    private func updateChatMessage(_ id: UUID, bondID: String, _ change: (inout ChatMessage) -> Void) {
        guard var list = messagesByBond[bondID], let i = list.firstIndex(where: { $0.id == id }) else { return }
        change(&list[i])
        messagesByBond[bondID] = list
        ChatArchive.save(messagesByBond)
    }

    /// A photo was opened. A timed one starts its timer the first time, and is deleted from
    /// this phone when the time is up (also if the app was closed meanwhile: see `sweepChatPhotos`).
    func openChatPhoto(_ msg: ChatMessage) {
        guard msg.isTimed, msg.expired != true else { return }
        if msg.openedAt == nil { updateChatMessage(msg.id, bondID: msg.bondID) { $0.openedAt = Date() } }
        let left = (chatMessage(msg.id, bondID: msg.bondID) ?? msg).viewTimeLeft()
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64((left + 0.05) * 1_000_000_000))
            self.sweepChatPhotos()
        }
    }

    /// Deletes every timed photo whose time is up, leaving "Photo expired" in the chat.
    func sweepChatPhotos() {
        var changed = false
        for (bondID, list) in messagesByBond {
            var list = list
            for i in list.indices where list[i].isTimed && list[i].expired != true
                && list[i].openedAt != nil && list[i].viewTimeLeft() <= 0 {
                if let file = list[i].imageFile { ChatArchive.deleteImage(file) }
                list[i].imageFile = nil
                list[i].expired = true
                changed = true
            }
            if changed { messagesByBond[bondID] = list }
        }
        if changed { ChatArchive.save(messagesByBond) }
    }

    /// A screenshot was taken while a partner's photo was open: they're told in the chat.
    func reportPhotoScreenshot(_ msg: ChatMessage) {
        guard msg.senderID != myUserID, msg.senderID != ChatMessage.legacySelf else { return }
        Task { await sendChatText("📸 I took a screenshot of your photo", toBondID: msg.bondID) }
    }

    /// Wakes the partner's phone so the message arrives now. The notification never shows
    /// what was said — Private Space stays private on a lock screen.
    private func pushChat(_ bond: Bond) async {
        let me = store.profile.name.isEmpty ? "Someone" : store.profile.name
        await pushPartner(bondID: bond.id, title: me, body: "New message in Private Space", group: "m")
    }

    // MARK: - Original-backend encrypted chat (disabled: App Check)

    /// Forgets any keys generated by the disabled original-backend chat.
    func resetLegacyChat() {
        store.legacyChatEnabled = false
        chat.store.reset()
        legacyChatStatus = ""
    }
}
