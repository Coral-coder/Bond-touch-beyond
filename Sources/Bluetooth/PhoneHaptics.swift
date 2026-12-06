import AudioToolbox
import CoreHaptics
import UIKit

/// Plays a touch or heartbeat on the phone's own vibration motor, the way the bracelet would —
/// the stand-in when the bracelet isn't connected.
///
/// iOS only lets an app drive the haptic engine while it's in the foreground. In the background
/// the partner's push notification buzzes the phone instead, and the bracelet plays the touch
/// when it reconnects.
final class PhoneHaptics {
    /// One engine for the app (the model's, and the touch bar's while you draw).
    static let shared = PhoneHaptics()

    private var engine: CHHapticEngine?
    private var player: CHHapticPatternPlayer?
    /// The buzz held while a finger is on the touch bar.
    private var hold: CHHapticAdvancedPatternPlayer?

    private var canPlay: Bool { UIApplication.shared.applicationState == .active }

    /// Replays a touch one to one with the finger that made it: buzzing while the finger was
    /// down, still while it was lifted. Generation 2 (on/off milliseconds): each press is a
    /// buzz of its length. Generation 3 (50 ms bar samples): each press is a buzz for as long
    /// as the finger stayed down, getting sharper toward the end of the bar, so a slide feels
    /// like it moves; two fingers feel stronger.
    func play(_ touch: TouchMessage) {
        play(touch.generation == 3 ? Self.events(samples: touch.pattern) : Self.events(onOff: touch.pattern))
    }

    /// A heartbeat: a strong "lub" and a softer "dub" per beat, at `bpm`, for `seconds`.
    func playHeartbeat(bpm: Int, seconds: Double = 5) {
        let period = 60.0 / Double(min(max(bpm, 30), 220))
        var events: [CHHapticEvent] = []
        var t = 0.0
        while t < seconds {
            events.append(Self.buzz(at: t, duration: 0.12, intensity: 1.0, sharpness: 0.25))
            if period > 0.4 { events.append(Self.buzz(at: t + 0.22, duration: 0.08, intensity: 0.55, sharpness: 0.2)) }
            t += period
        }
        play(events)
    }

    // MARK: - In the background

    /// The touch's rhythm while the app runs in the background, where iOS doesn't let apps
    /// drive the haptic engine: the system vibration, once per press (a heartbeat: once per
    /// beat). Each system buzz lasts ~0.4 s, so presses closer than that merge into one.
    func playRhythmInBackground(_ touch: TouchMessage) {
        // Best: the system's own patterned vibration (private; looked up at run time, so it
        // simply isn't used where missing) — the exact rhythm at full strength, in one go.
        if let vibrate = Self.playWithVibration {
            var on: [Int] = []
            if let bpm = touch.heartbeatBPM {
                let period = Int(EKG.period(bpm: bpm) * 1000)
                var total = 0
                while total < 5000 { on += [140, max(period - 140, 60)]; total += period }
            } else {
                var total = 0
                for ms in touch.onOffMs where total < 10_000 { on.append(max(ms, 1)); total += max(ms, 1) }
            }
            var vibe: [Any] = []
            for (i, ms) in on.enumerated() { vibe.append(i % 2 == 0); vibe.append(i % 2 == 0 ? max(ms, 60) : ms) }
            vibrate(kSystemSoundID_Vibrate, nil, ["VibePattern": vibe, "Intensity": 1.0] as NSDictionary)
            return
        }
        var starts: [Double] = []
        if let bpm = touch.heartbeatBPM {
            let period = EKG.period(bpm: bpm)
            var at = 0.0
            while at < 5 { starts.append(at + EKG.spikeAt); at += period }
        } else {
            var at = 0.0
            for (i, ms) in touch.onOffMs.enumerated() {
                if i % 2 == 0 { starts.append(at) }
                at += Double(max(ms, 0)) / 1000
                if at > 10 { break }
            }
        }
        var last = -1.0
        let bg = UIApplication.shared.beginBackgroundTask(withName: "touch-rhythm")
        for s in starts where s - last >= 0.45 {
            last = s
            DispatchQueue.main.asyncAfter(deadline: .now() + s) { AudioServicesPlaySystemSound(kSystemSoundID_Vibrate) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + last + 1) { UIApplication.shared.endBackgroundTask(bg) }
    }

    private typealias PlayWithVibration = @convention(c) (UInt32, AnyObject?, NSDictionary) -> Void
    private static let playWithVibration: PlayWithVibration? = {
        guard let h = dlopen("/System/Library/Frameworks/AudioToolbox.framework/AudioToolbox", RTLD_NOW),
              let s = dlsym(h, "AudioServicesPlaySystemSoundWithVibration") else { return nil }
        return unsafeBitCast(s, to: PlayWithVibration.self)
    }()

    // MARK: - Patterns

    private static func events(onOff pattern: [Int]) -> [CHHapticEvent] {
        var events: [CHHapticEvent] = []
        var t = 0.0
        for (i, ms) in pattern.enumerated() {
            let d = Double(max(ms, 0)) / 1000
            if i % 2 == 0, d > 0 {
                events.append(knock(at: t, intensity: 1, sharpness: 0.5))
                events.append(buzz(at: t, duration: max(d, 0.04), intensity: 1, sharpness: 0.4))
            }
            t += d
            if t > 10 { break }
        }
        return events
    }

    /// One to one with the finger: each press is one buzz that starts as the finger lands
    /// (with a crisp knock, so quick taps stay separate) and stops as it lifts, and a lift is
    /// silence. While the finger slides, the buzz changes with it.
    private static func events(samples: [Int]) -> [CHHapticEvent] {
        let slot = Double(TouchPattern.sampleMs) / 1000
        let all = Array(samples.prefix(TouchPattern.maxSamples))
        func feel(_ sample: Int) -> (intensity: Float, sharpness: Float)? {
            let fingers = TouchPattern.fingers(in: sample)
            guard !fingers.isEmpty else { return nil }
            let position = Double(fingers.reduce(0, +)) / Double(fingers.count) / Double(TouchPattern.positions - 1)
            return (fingers.count > 1 ? 1.0 : Float(0.75 + 0.25 * position), Float(0.15 + 0.7 * position))
        }
        var events: [CHHapticEvent] = []
        var i = 0
        while i < all.count {
            guard let first = feel(all[i]) else { i += 1; continue }
            // The press starts here.
            events.append(knock(at: Double(i) * slot, intensity: first.intensity, sharpness: max(first.sharpness, 0.5)))
            var j = i
            while j < all.count, let f = feel(all[j]) {
                // A stretch of the press where the finger stays put is one continuous buzz.
                var k = j + 1
                while k < all.count, let g = feel(all[k]), g == f { k += 1 }
                events.append(buzz(at: Double(j) * slot, duration: Double(k - j) * slot,
                                   intensity: f.intensity, sharpness: f.sharpness))
                j = k
            }
            i = j
        }
        return events
    }

    private static func knock(at time: Double, intensity: Float, sharpness: Float) -> CHHapticEvent {
        CHHapticEvent(eventType: .hapticTransient,
                      parameters: [CHHapticEventParameter(parameterID: .hapticIntensity, value: intensity),
                                   CHHapticEventParameter(parameterID: .hapticSharpness, value: sharpness)],
                      relativeTime: time)
    }

    private static func buzz(at time: Double, duration: Double, intensity: Float, sharpness: Float) -> CHHapticEvent {
        CHHapticEvent(eventType: .hapticContinuous,
                      parameters: [CHHapticEventParameter(parameterID: .hapticIntensity, value: intensity),
                                   CHHapticEventParameter(parameterID: .hapticSharpness, value: sharpness)],
                      relativeTime: time, duration: duration)
    }

    /// Stops whatever is playing (a heartbeat cut short).
    func stop() {
        try? player?.stop(atTime: CHHapticTimeImmediate)
    }

    /// A touch just went: a firm double knock, so you feel it leave.
    func sent() {
        play([Self.buzz(at: 0, duration: 0.06, intensity: 1.0, sharpness: 0.7),
              Self.buzz(at: 0.11, duration: 0.09, intensity: 0.8, sharpness: 0.5)])
    }

    // MARK: - While drawing

    /// A finger landed on the touch bar: a continuous buzz starts, as the partner will feel it.
    /// `position` 0…1 along the bar sets its sharpness; `fingers` (1 or 2) its strength.
    func holdBegin(position: Double, fingers: Int) {
        guard canPlay, CHHapticEngine.capabilitiesForHardware().supportsHaptics, let engine = startedEngine() else { return }
        holdEnd()
        // Long enough for the whole touch window; stopped when the finger lifts.
        let event = Self.buzz(at: 0, duration: 30, intensity: 1, sharpness: 0.5)
        guard let pattern = try? CHHapticPattern(events: [event], parameters: []),
              let p = try? engine.makeAdvancedPlayer(with: pattern) else { return }
        hold = p
        try? p.start(atTime: CHHapticTimeImmediate)
        holdUpdate(position: position, fingers: fingers)
    }

    /// The finger moved: the buzz follows it — sharper toward the end of the bar, stronger
    /// with two fingers.
    func holdUpdate(position: Double, fingers: Int) {
        guard let hold else { return }
        let intensity = Float(fingers > 1 ? 1.0 : 0.55 + 0.35 * position)
        let sharpness = Float(0.15 + 0.7 * position)
        try? hold.sendParameters([CHHapticDynamicParameter(parameterID: .hapticIntensityControl, value: intensity, relativeTime: 0),
                                  CHHapticDynamicParameter(parameterID: .hapticSharpnessControl, value: sharpness, relativeTime: 0)],
                                 atTime: CHHapticTimeImmediate)
    }

    /// The finger lifted.
    func holdEnd() {
        try? hold?.stop(atTime: CHHapticTimeImmediate)
        hold = nil
    }

    // MARK: - Engine

    private func play(_ events: [CHHapticEvent]) {
        guard canPlay, !events.isEmpty else { return }
        guard CHHapticEngine.capabilitiesForHardware().supportsHaptics, let engine = startedEngine() else {
            Self.playRhythm(events)   // no Core Haptics: the same rhythm on the system vibration
            return
        }
        do {
            try start(events, on: engine)
        } catch {
            // Usually the engine had stopped (it shuts down when idle, or the system reset it):
            // start it again and play once more, rather than one buzz for the whole touch.
            player = nil
            do {
                try engine.start()
                try start(events, on: engine)
            } catch {
                Self.playRhythm(events)
            }
        }
    }

    private func start(_ events: [CHHapticEvent], on engine: CHHapticEngine) throws {
        let pattern = try CHHapticPattern(events: events, parameters: [])
        // Whatever was playing stops; if it can't (its engine already stopped), it's silent anyway.
        try? player?.stop(atTime: CHHapticTimeImmediate)
        player = try engine.makePlayer(with: pattern)
        try player?.start(atTime: CHHapticTimeImmediate)
    }

    /// The events' rhythm (when each buzz is on and off) on the system vibration, in one go —
    /// the fallback when Core Haptics can't play it. One plain buzz only if even that is missing.
    private static func playRhythm(_ events: [CHHapticEvent]) {
        var spans = events.filter { $0.type == .hapticContinuous }
            .map { (start: $0.relativeTime, end: $0.relativeTime + $0.duration) }
            .sorted { $0.start < $1.start }
        if spans.isEmpty { spans = events.map { (start: $0.relativeTime, end: $0.relativeTime + 0.05) } }
        guard let vibrate = playWithVibration, !spans.isEmpty else {
            AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
            return
        }
        // Back-to-back spans (a slide) are one press.
        var merged: [(start: Double, end: Double)] = []
        for s in spans {
            if let last = merged.last, s.start <= last.end + 0.001 {
                merged[merged.count - 1].end = max(last.end, s.end)
            } else {
                merged.append(s)
            }
        }
        var vibe: [Any] = []
        var t = merged[0].start
        for s in merged {
            if s.start > t { vibe += [false, Int(((s.start - t) * 1000).rounded())] }
            vibe += [true, max(Int(((s.end - s.start) * 1000).rounded()), 40)]
            t = s.end
        }
        vibrate(kSystemSoundID_Vibrate, nil, ["VibePattern": vibe, "Intensity": 1.0] as NSDictionary)
    }

    private func startedEngine() -> CHHapticEngine? {
        if engine == nil {
            engine = try? CHHapticEngine()
            engine?.isAutoShutdownEnabled = true
            engine?.resetHandler = { [weak self] in try? self?.engine?.start() }
        }
        try? engine?.start()
        return engine
    }
}
