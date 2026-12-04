import UIKit
import os

// ScreenAwake — the ONE owner of `UIApplication.isIdleTimerDisabled`.
//
// Before this, three places wrote the global Boolean directly (Create view, Create coordinator) and the camera
// wrote nothing, so the phone auto-locked mid-recording and `appResignActive` cut the clip short. Separate
// writers also clear each other: Create ending would re-enable auto-lock while another screen still needs it.
//
// Model: named, idempotent claims. `hold(key)` adds a claim (holding the same key twice is still one claim, so
// repeated `onAppear` cannot leak); `release(key)` removes it (releasing an unknown key is a no-op). The idle
// timer is disabled exactly while at least one claim exists AND the app is in the foreground: on background
// the claims are kept but suspended (the display is never held awake in the background), and they apply again
// on foreground return. Nothing here grants background execution.
//
// SELF-HEALING (2026-12-03): the owner's phone auto-locked mid-create while both Create claims were held. This
// type used to write the flag only when its OWN cached value changed, so if anything else cleared the real flag
// (system frameworks may reset it, e.g. around media playback or app activation), the cache still said "held" and
// nothing ever wrote it back. Now every decision compares against the REAL flag (`read`), the claim is
// re-asserted on every activation and every `reassertInterval` while a claim exists, and an external reset is
// logged (`screen-awake` category) so the cause is visible in Console.
@MainActor
final class ScreenAwake {
    static let shared = ScreenAwake(apply: { UIApplication.shared.isIdleTimerDisabled = $0 },
                                    read: { UIApplication.shared.isIdleTimerDisabled },
                                    appIsActive: UIApplication.shared.applicationState != .background,
                                    observeLifecycle: true)

    /// How often a held claim re-checks the real flag (only on the shared, lifecycle-observing instance).
    nonisolated static let reassertInterval: TimeInterval = 10

    private let apply: (Bool) -> Void
    /// Reads the REAL flag. nil (tests) = trust the last written value.
    private let read: (() -> Bool)?
    private var claims = Set<String>()
    private var appIsActive: Bool
    /// What was last written. iOS starts with auto-lock ON (false), so nothing is written until a change.
    private var applied = false
    private var observers: [NSObjectProtocol] = []
    private let periodicReassert: Bool
    private var reassertTask: Task<Void, Never>?
    /// How many times the real flag was found cleared while a claim was held (diagnostics + tests).
    private(set) var externalResetCount = 0
    nonisolated private static let log = Logger(subsystem: "ai.yotale.story", category: "screen-awake")

    /// `apply` sets the real idle-timer flag; `read` reads it back. Tests inject recorders.
    init(apply: @escaping (Bool) -> Void, read: (() -> Bool)? = nil, appIsActive: Bool = true,
         observeLifecycle: Bool = false) {
        self.apply = apply
        self.read = read
        self.appIsActive = appIsActive
        self.periodicReassert = observeLifecycle
        if observeLifecycle {
            let nc = NotificationCenter.default
            observers.append(nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil,
                                            queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.setAppActive(false) }
            })
            observers.append(nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil,
                                            queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.setAppActive(true) }
            })
            // Activation without a background trip (a call, Siri, Control Center, a system sheet) can also
            // leave the flag reset: re-check it every time the app becomes active.
            observers.append(nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil,
                                            queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.appIsActive = true
                    self.reassert()
                }
            })
        }
    }

    /// Claim "keep the screen on" under `key` (idempotent).
    func hold(_ key: String) {
        claims.insert(key)
        update()
    }

    /// Drop the claim under `key` (idempotent; never touches other keys).
    func release(_ key: String) {
        claims.remove(key)
        update()
    }

    func isHeld(_ key: String) -> Bool { claims.contains(key) }
    var activeClaims: Set<String> { claims }
    /// Whether the idle timer is currently disabled by this owner.
    var isScreenHeldAwake: Bool { applied }

    /// Lifecycle input (wired to background/foreground notifications on the shared instance).
    func setAppActive(_ active: Bool) {
        appIsActive = active
        update()
    }

    /// Re-check the REAL flag against what the claims want, and write it back if something else changed it.
    func reassert() {
        update()
    }

    private func update() {
        let want = appIsActive && !claims.isEmpty
        let actual = read?() ?? applied
        if applied == want && actual == want { schedulePeriodicReassert(); return }
        if applied == want && actual != want {
            externalResetCount += 1
            Self.log.notice("idle timer flag was reset externally (want=\(want, privacy: .public) claims=\(self.claims.count, privacy: .public)) -> re-applying")
        }
        applied = want
        apply(want)
        schedulePeriodicReassert()
    }

    /// While a claim is held in the foreground, re-check the real flag periodically. Stops by itself once no
    /// claim is held or the app is in the background.
    private func schedulePeriodicReassert() {
        guard periodicReassert else { return }
        let needed = appIsActive && !claims.isEmpty
        if !needed { reassertTask?.cancel(); reassertTask = nil; return }
        guard reassertTask == nil else { return }
        reassertTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.reassertInterval * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.reassertTask = nil
            self.update()   // reschedules itself while still needed
        }
    }
}

// CaptureScreenAwake — the camera screen's use of ScreenAwake.
//
//  • While RECORDING: always held (an auto-lock would end the clip).
//  • While the capture screen is open but idle: held for `idleWindow` after the last interaction (opening the
//    camera, zoom, focus, record/stop, idea actions), so framing a shot is not interrupted by auto-lock, but a
//    camera left open on a table does not burn the display forever. After the window, normal auto-lock applies.
//  • On close: both claims released.
// Keys include an instance id, so two capture screens can never release each other's claim.
@MainActor
final class CaptureScreenAwake {
    nonisolated static let defaultIdleWindow: TimeInterval = 120

    private let awake: ScreenAwake
    private let idleWindow: TimeInterval
    private let sleep: (TimeInterval) async -> Void
    private let previewKey: String
    private let recordingKey: String
    private var idleTask: Task<Void, Never>?
    private var recording = false
    private var visible = false
    private var lastArmed: Date?
    private let now: () -> Date

    /// `awake` defaults to the shared owner (resolved here, on the main actor).
    init(awake: ScreenAwake? = nil,
         idleWindow: TimeInterval = CaptureScreenAwake.defaultIdleWindow,
         sleep: @escaping (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) },
         now: @escaping () -> Date = Date.init) {
        self.awake = awake ?? .shared
        self.now = now
        self.idleWindow = idleWindow
        self.sleep = sleep
        let id = UUID().uuidString.prefix(8)
        previewKey = "camera.preview.\(id)"
        recordingKey = "camera.recording.\(id)"
    }

    func appear() {
        visible = true
        interaction()
    }

    /// Any user action on the capture screen re-arms the idle window.
    func interaction() {
        guard visible else { return }
        // Continuous gestures (pinch fires ~60×/s) re-arm at most every quarter window (≤ 1 s).
        let t = now()
        if awake.isHeld(previewKey), let last = lastArmed, t.timeIntervalSince(last) < min(1, idleWindow / 4) { return }
        lastArmed = t
        awake.hold(previewKey)
        idleTask?.cancel()
        let window = idleWindow
        idleTask = Task { [weak self] in
            await self?.sleep(window)
            guard !Task.isCancelled else { return }
            self?.idleExpired()
        }
    }

    func recordingChanged(_ isRecording: Bool) {
        recording = isRecording
        if isRecording {
            awake.hold(recordingKey)
        } else {
            awake.release(recordingKey)
            interaction()   // stopping is an interaction: keep the preview awake for the next shot
        }
    }

    func disappear() {
        visible = false
        idleTask?.cancel()
        idleTask = nil
        lastArmed = nil
        recording = false
        awake.release(previewKey)
        awake.release(recordingKey)
    }

    private func idleExpired() {
        idleTask = nil
        lastArmed = nil
        awake.release(previewKey)   // the recording claim (if any) is untouched
    }

    var holdsPreview: Bool { awake.isHeld(previewKey) }
    var holdsRecording: Bool { awake.isHeld(recordingKey) }
}
