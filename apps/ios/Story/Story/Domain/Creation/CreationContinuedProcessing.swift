import Foundation
import BackgroundTasks
import os

// CreationContinuedProcessing — asks iOS (26+) to keep a user-started Story creation running when the user leaves
// YoTale or the phone locks, via a BGContinuedProcessingTask. The system shows the progress on the Lock Screen /
// in the Dynamic Island, and the user can stop it there.
//
// It is a SUPERVISOR around StoryCreationCoordinator, never a second pipeline: the coordinator's run keeps doing
// the work; this only holds the system task open and reports progress the coordinator already knows.
//
// What it does and does not buy (be honest about this in UI and reviews):
//  - Preparation (clip restore, frame extraction for the planner) and the plan poll keep running in the
//    background. These are CPU + network work.
//  - The final export needs the GPU. iOS grants background GPU only where
//    `BGTaskScheduler.supportedResources` contains `.gpu` AND the app has the Background GPU Access capability.
//    On iPhone that is not available today, so the export is still interrupted in the background; MediaEngineV1
//    then waits for the foreground and re-exports (AVError.operationInterrupted recovery) instead of failing.
//  - Nothing is guaranteed: the system may refuse (`submit` throws) or expire the task. Either way the run is
//    simply suspended with the app and continues on the next foreground; no work is dropped or re-billed.
//
// Progress: during rendering it is the export's real progress. Before that (preparing / planning, where the
// device is waiting on its own extraction or on the server) it is an ESTIMATE that creeps toward 40% so the
// system does not expire a task whose progress never moves. It never goes backwards (high-water), so a
// re-export after an interruption does not visibly reset the system UI.
@MainActor
enum CreationContinuedProcessing {
    /// Must match Info.plist `BGTaskSchedulerPermittedIdentifiers` ($(PRODUCT_BUNDLE_IDENTIFIER).story.create).
    static var identifier: String { (Bundle.main.bundleIdentifier ?? "app.yotale") + ".story.create" }
    nonisolated private static let log = Logger(subsystem: "ai.yotale.story", category: "create-continued")

    /// The Story whose run currently owns the system task, and how to read its progress (0...1).
    private static var activeStory: UUID?
    private static var progressSource: (() -> Double)?
    private static var registered = false
    private static var taskBox: AnyObject?

    /// Call when a create/resume run starts. Never blocks and never fails the run.
    static func begin(storyId: UUID, fraction: @escaping () -> Double) {
        activeStory = storyId
        progressSource = fraction
        guard #available(iOS 26.0, *) else { return }
        if taskBox != nil { return }   // a task is already open; it now reports this run
        submit()
    }

    /// Call when that run ends (completed, failed or cancelled). Ignored for a run that does not own the task.
    static func end(storyId: UUID, success: Bool) {
        guard activeStory == storyId else { return }
        activeStory = nil
        progressSource = nil
        guard #available(iOS 26.0, *) else { return }
        finish(success: success)
    }

    /// Estimated progress before rendering: creeps toward `cap` with time constant `tau` seconds.
    nonisolated static func estimatedPreRenderFraction(elapsed: TimeInterval, cap: Double = 0.4,
                                                       tau: TimeInterval = 90) -> Double {
        guard elapsed > 0 else { return 0 }
        return cap * (1 - exp(-elapsed / tau))
    }

    /// Map a run's state to the system progress fraction (pure; unit-tested).
    nonisolated static func fraction(for state: StoryCreationCoordinator.State, elapsed: TimeInterval) -> Double {
        switch state {
        case .rendering(let p): return 0.4 + 0.6 * max(0, min(1, p))
        case .completed: return 1
        case .idle, .failed, .cancelled: return 0
        case .preparing, .planning, .validating: return estimatedPreRenderFraction(elapsed: elapsed)
        }
    }

    // MARK: - iOS 26 continued processing

    @available(iOS 26.0, *)
    private static func submit() {
        if !registered {
            // Dynamic registration immediately before submit is the documented pattern for continued tasks.
            let ok = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { task in
                guard let task = task as? BGContinuedProcessingTask else {
                    task.setTaskCompleted(success: false)
                    return
                }
                let box = CreateTaskBox(task)
                Task { @MainActor in supervise(box) }
            }
            guard ok else { log.error("create bgtask register failed"); return }
            registered = true
        }
        let request = BGContinuedProcessingTaskRequest(identifier: identifier,
                                                       title: L10n.t("Creating your Story…"),
                                                       subtitle: L10n.t("Getting your moments ready…"))
        // Start now or not at all: the user just tapped create and is watching.
        request.strategy = .fail
        let gpu = BGTaskScheduler.supportedResources.contains(.gpu)
        if gpu { request.requiredResources = .gpu }
        do {
            try BGTaskScheduler.shared.submit(request)
            log.info("create bgtask submitted gpu=\(gpu, privacy: .public)")
        } catch {
            // Unavailable (Simulator) / not permitted / too many requests: foreground-only, as before.
            log.error("create bgtask submit refused: \(String(describing: error), privacy: .public)")
        }
    }

    @available(iOS 26.0, *)
    private static func supervise(_ box: CreateTaskBox) {
        let task = box.task
        guard activeStory != nil else { task.setTaskCompleted(success: true); return }   // run ended first
        taskBox = box
        log.info("create bgtask started")
        task.expirationHandler = {
            // System expiry or the user stopped it from the system UI. The run is NOT cancelled: it is
            // suspended with the app and continues on the next foreground (export re-runs if interrupted).
            Task { @MainActor in
                log.info("create bgtask EXPIRED")
                finish(success: false)
            }
        }
        Task { @MainActor in
            let units: Int64 = 1000
            task.progress.totalUnitCount = units
            while let current = taskBox as? CreateTaskBox, current === box, let f = progressSource {
                // Keep one unit back until the run really finishes (finish() fills it).
                let value = min(units - 1, Int64(max(0, min(1, f())) * Double(units)))
                task.progress.completedUnitCount = max(task.progress.completedUnitCount, value)
                let rendering = Double(task.progress.completedUnitCount) / Double(units) >= 0.4
                task.updateTitle(L10n.t("Creating your Story…"),
                                 subtitle: rendering ? L10n.t("Putting your Story together…") : L10n.t("Planning your Story…"))
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    @available(iOS 26.0, *)
    private static func finish(success: Bool) {
        guard let box = taskBox as? CreateTaskBox else { return }
        taskBox = nil
        if success { box.task.progress.completedUnitCount = box.task.progress.totalUnitCount }
        log.info("create bgtask completed success=\(success, privacy: .public)")
        box.task.setTaskCompleted(success: success)
    }
}

/// BGTask is not Sendable; the supervisor hops straight onto the main actor, so a box is enough.
@available(iOS 26.0, *)
private final class CreateTaskBox: @unchecked Sendable {
    let task: BGContinuedProcessingTask
    init(_ t: BGContinuedProcessingTask) { task = t }
}
