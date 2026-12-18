import Foundation

extension AppModel {
    /// What partners see: your latest mood (from the last 12 hours) and battery.
    func myMoodShare() -> MoodShare? {
        let recent = battery.entries.last.flatMap { Date().timeIntervalSince($0.at) < 12 * 3600 ? $0 : nil }
        guard Feature.stress.isOn, let level = battery.battery else { return nil }
        let bodyLevel = level < 20 ? "low" : "ok"
        let face = Stress.face(100 - level)
        var share = MoodShare(emoji: recent?.emoji ?? face.emoji, label: recent?.label ?? face.label,
                              battery: level, level: recent?.level ?? bodyLevel, at: recent?.at ?? Date())
        share.series = battery.series.suffix(60).map { [$0.at.timeIntervalSince1970.rounded(), ($0.hrv * 10).rounded() / 10, $0.stress.rounded()] }
        share.heartRate = battery.heartRate.suffix(144).map { [$0.at.timeIntervalSince1970.rounded(), $0.bpm] }
        return share
    }

    /// Logs how you're feeling: shared quietly at once; if you're stressed or overwhelmed,
    /// every partner also gets a gentle notification.
    func logMood(_ entry: MoodEntry) async {
        battery.log(entry)
        // A low mood changes how the Where-we-stand check-in reminder is worded.
        scheduleStandReminders()
        await publishPresence(force: true)
        if entry.level == "stressed" || entry.level == "overwhelmed" {
            await alertPartnersForCare("is feeling \(entry.label.lowercased()) \(entry.emoji) — a gentle touch might help 💛")
        }
    }

    /// Whether partners have been told about the low spell you're in, and when the last
    /// "running on empty" went out. Kept across launches: held in memory alone, every fresh
    /// start of the app told them again.
    private static let lowAlertSentKey = "batteryLowAlertSent"
    private static let lowAlertAtKey = "batteryLowAlertAt"

    /// Re-reads the body battery every 30 minutes; a drop to very low tells partners once
    /// (not again until it has clearly recovered, and never more than once in 6 hours).
    func refreshBatteryIfDue() async {
        guard Feature.stress.isOn, Date().timeIntervalSince(lastBatteryRead) > 30 * 60 else { return }
        // Locked phone: nothing read, so try again next time rather than in 30 minutes.
        guard await battery.refresh() else { return }
        lastBatteryRead = Date()
        guard let b = battery.bodyBattery else { return }
        let defaults = UserDefaults.standard
        if b >= 25 {
            // Clearly recovered (not just hovering around 15): the next drop tells them again.
            defaults.set(false, forKey: Self.lowAlertSentKey)
        } else if b < 15, !defaults.bool(forKey: Self.lowAlertSentKey) {
            if await alertPartnersForCare("is running on empty 🪫 — some love would help 💛") {
                defaults.set(true, forKey: Self.lowAlertSentKey)
            }
        }
    }

    /// Returns whether the alert went out (it's held back when sharing is off, or too soon
    /// after the last one).
    @discardableResult
    private func alertPartnersForCare(_ text: String) async -> Bool {
        let low = text.contains("🪫")
        // The low alert's 6-hour floor holds across launches too (`lastCareAlert` starts
        // afresh each time the app does).
        let lastLow = Date(timeIntervalSince1970: UserDefaults.standard.double(forKey: Self.lowAlertAtKey))
        guard Feature.stress.isOn, UserDefaults.standard.object(forKey: "shareMood") as? Bool ?? true,
              Date().timeIntervalSince(low ? max(lastCareAlert, lastLow) : lastCareAlert) > (low ? 6 * 3600 : 60) else { return false }
        lastCareAlert = Date()
        if low { UserDefaults.standard.set(lastCareAlert.timeIntervalSince1970, forKey: Self.lowAlertAtKey) }
        let me = store.profile.name.isEmpty ? "Your partner" : store.profile.name
        for p in cloudPartners {
            await pushPartner(bondID: p.id, title: "💛 \(me)", body: "\(me) \(text)", group: "c", sound: "default")
        }
        return true
    }
}
