import Foundation
import SwiftData
import CoreGraphics
#if canImport(UIKit)
import UIKit
#endif

// StoryCreationCoordinator — R-c Batch A.
//
// The consumer Create-My-Story engine: it drives ONE Story from its already-
// persisted inputs (resolved CreativeIntent + completed MomentUnderstanding[] +
// local assets) through PLAN -> VALIDATE -> RENDER -> a real persisted
// GeneratedOutputModel. It makes NO creative decisions (the Edit Planner plans)
// and NO rendering decisions (MediaEngineV1 renders the frozen plan); it
// orchestrates, validates deterministically before touching AVFoundation, and
// persists the result.
//
// NO-MUSIC milestone, but MUSIC-READY: every music input is an OPTIONAL seam
// (defaulted nil). R-c always passes nil; when a future MusicPlan engine supplies
// a soundtrackURL / analysis, those thread straight into MediaEngineInputs with
// no new domain contract and no change to this state machine.
//
// This is NOT UI (Batch B owns screens). It is @MainActor + Observable so a Batch B
// view can observe `state` / `isCreating` directly.

// MARK: - Seams (protocols so tests inject fakes; prod wires the real services)

/// The render seam. Wraps `MediaEngineV1.render` so a test can substitute a fake
/// that returns a RenderResult (or throws) WITHOUT running AVFoundation.
protocol StoryRendering {
    func render(_ inputs: MediaEngineInputs,
                progress: ((Float) -> Void)?,
                shouldCancel: (() -> Bool)?) async throws -> RenderResult
}

/// Production renderer: the real MediaEngineV1. Device/Xcode-gated at runtime.
struct MediaEngineRenderer: StoryRendering {
    func render(_ inputs: MediaEngineInputs,
                progress: ((Float) -> Void)?,
                shouldCancel: (() -> Bool)?) async throws -> RenderResult {
        try await MediaEngineV1().render(inputs, progress: progress, shouldCancel: shouldCancel)
    }
}

// MARK: - Errors surfaced into `failed(message:)`

enum StoryCreationError: Error, LocalizedError, Equatable {
    case missingPrerequisite(String)   // no usable Moments, no target duration, etc. — honest, never invented
    case planUnavailable               // planner 503 — the server refused to fabricate a plan
    case planInfeasible(String)        // planner 422 — carries the server reason
    case planTransport(String)         // transport / unexpected planner failure
    case invalidPlan(String)           // our deterministic validator rejected the plan (pre-AVFoundation)
    case renderFailed(String)          // the renderer threw
    case alreadyCreating               // duplicate-job guard
    /// The plan could not satisfy the hard directives even after repair (backend `invalid_after_repair`) —
    /// typically too many exclusions / an over-constrained instruction. NOT transient: retrying the same
    /// instruction fails identically, so the UI must ask the user to loosen/adjust the instruction, never
    /// offer a plain Retry.
    case directivesUnsatisfiable(String)
    /// invalid_after_repair with NO hard directives in the request — an honest PLANNER/technical failure, not a
    /// user-instruction conflict. Bounded retry is appropriate (a nondeterministic planner may succeed), and
    /// the copy must NOT blame the user's instruction. Issue 2.
    case invalidPlanOutput(String)
    /// The requested edit is not something the renderer can do (color/filters/effects/reframe/stabilize/
    /// overlays — backend `unsupported_operation`). NOT transient: retrying fails identically, so the UI
    /// explains the limitation and never offers a plain Retry. The selected version is kept unchanged.
    case unsupportedOperation(String)
    /// A targeted revise's plan would change clips the user did NOT ask to change (backend
    /// `preservation_violation`). This is NOT material insufficiency and must NOT carry the "can't fill the
    /// target" duration prefix — the current version was kept unchanged and the user should rephrase or use
    /// Create Another Version. NOT transient; no plain Retry.
    case preservationViolation(String)
    /// Deterministic PREFLIGHT verdict: the Story's material can't reach the target's lower tolerance bound.
    /// Carries the conservative achievable estimate, the requested target, and (when a shorter Story is
    /// possible) a suggested target. This is NOT a technical failure — the UI offers an actionable duration
    /// choice, never a plain Retry, and the planner is NEVER called with the impossible target.
    case insufficientMaterial(achievable: Double, requested: Double, suggested: Double?)

    /// A real usage-limit denial (enforce mode): the backend returned 429 quota_exceeded or 503 quota-store
    /// unavailable. NOT a technical failure and NOT material-infeasible — carries an honest, scope-specific
    /// message and never a plain Retry (retrying hits the same cap). The current version is kept unchanged.
    case quotaDenied(String)
    /// Billing V1 (HTTP 402): the plan's allowance or trial does not permit this video. Carries the server's typed code and
    /// action so the UI can open the right screen. Not a technical failure; never a plain Retry.
    case entitlementDenied(BillingDenial)
    /// Billing V2: temporary capacity (429 `busy`) or a quota-store outage (503). Retryable: the UI offers the honest "Try again".
    case capacityBusy

    var errorDescription: String? {
        switch self {
        case .missingPrerequisite(let w): return w
        case .planUnavailable: return L10n.t("The Edit Planner is temporarily unavailable. Please retry.")
        case .planInfeasible(let r): return L10n.t("This Story's material can't fill the target: \(r)")
        case .planTransport(let r): return L10n.t("Couldn't reach the Edit Planner: \(r)")
        case .invalidPlan(let r): return L10n.t("The plan can't be rendered: \(r)")
        case .renderFailed(let r): return L10n.t("Rendering failed: \(r)")
        case .alreadyCreating: return L10n.t("A video is already being created for this Story.")
        case .directivesUnsatisfiable(let detail):
            // Only blame the INSTRUCTION when the failure is genuinely about the directives conflicting with
            // each other / the footage (e.g. an explicit exclude set that leaves nothing, or contradictory
            // opening/ending/order). A MECHANICAL planner error that merely happened to occur on a request
            // that also carried directives (e.g. the model over-ran a clip's real length -> source-exceeds-
            // duration) is NOT the user's fault and must not tell them to "exclude fewer Moments". Classify by
            // the backend detail and fall back to an honest, non-blaming technical message.
            let d = detail.lowercased()
            let mechanical = ["source", "duration", "render", "speed", "output", "timeline", "segment"]
            if mechanical.contains(where: d.contains) {
                return L10n.t("I couldn't put together a valid edit this time — this is on my side, not your instruction. Please try again.")
            }
            return L10n.t("Your instruction couldn't be fully applied to this footage — some parts may conflict (for example an ordering or an exclude that leaves too little to work with). Try adjusting it.")
        case .invalidPlanOutput:
            // No user directives were involved — do NOT blame the instruction. Honest technical message.
            return L10n.t("I couldn't put together a valid edit this time. This is on my side, not your footage — please try again.")
        case .unsupportedOperation(let detail):
            // Prefer the backend's specific capability message; fall back to a clear generic one.
            let d = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            return d.isEmpty
                ? L10n.t("That kind of edit isn't supported yet — this app can re-cut, re-time, reorder, set transitions and change the soundtrack, but not color, filters or visual effects. Your current version was kept.")
                : d
        case .preservationViolation:
            // Phase 2: a distinct message — NOT the duration "can't fill the target" copy. The revise would
            // have changed clips the user did not ask to change, so the original was kept.
            return L10n.t("This change would have altered clips you didn't ask to change, so your current version was kept. Try naming the Moments to keep or move, or use Create Another Version for a fresh edit.")
        case .insufficientMaterial(let achievable, let requested, let suggested):
            let a = Int(achievable.rounded()), req = Int(requested.rounded())
            if let s = suggested {
                return L10n.t("There's about \(a)s of usable footage — not enough for a \(req)s Story. You can create a shorter \(Int(s.rounded()))s Story, or keep shooting.")
            }
            return L10n.t("There's only about \(a)s of usable footage — not enough for a \(req)s Story yet. Shoot or add a little more and try again.")
        case .quotaDenied(let m):
            // Surface the honest, scope-specific quota message built by the networking layer; never a retry.
            return m
        case .entitlementDenied(let d):
            return d.message
        case .capacityBusy:
            return L10n.t("YoTale is busy right now. Please try again in a moment.")
        }
    }
}

// MARK: - Coordinator

@MainActor
@Observable
final class StoryCreationCoordinator {

    /// The EXACT 8-state lifecycle (R-c Batch A spec).
    enum State: Equatable {
        case idle
        case preparing
        case planning
        case validating
        case rendering(progress: Double)
        case completed(GeneratedOutputModel)
        case failed(message: String)
        case cancelled

        static func == (lhs: State, rhs: State) -> Bool {
            switch (lhs, rhs) {
            case (.idle, .idle), (.preparing, .preparing), (.planning, .planning),
                 (.validating, .validating), (.cancelled, .cancelled):
                return true
            case let (.rendering(a), .rendering(b)): return a == b
            case let (.completed(a), .completed(b)): return a.id == b.id
            case let (.failed(a), .failed(b)): return a == b
            default: return false
            }
        }
    }

    // Observable surface for Batch B.
    private(set) var state: State = .idle { didSet { lastActivityAt = .now } }
    /// Last time this run visibly moved (state or sub-line change). A run that has not moved for
    /// `staleRunAfter` no longer holds its Story: a new Create cancels it and starts fresh (see claimActive).
    private(set) var lastActivityAt: Date = .now
    /// Honest, consumer-safe sub-line for the planning phase, driven by the REAL backend job status
    /// (queued -> "Queued for planning", running -> "Planning your Story", and once the critique pass starts
    /// "Refining the edit"). nil outside planning. No model/HTTP/stage-internal names.
    private(set) var planningSubstatus: String? { didSet { lastActivityAt = .now } }
    /// Duplicate-job guard: true while a creation is in flight for this coordinator's Story.
    private(set) var isCreating: Bool = false
    /// The structured error behind the CURRENT `.failed` state (nil otherwise). The UI reads this to decide
    /// whether to show a plain Retry (recoverable technical failure) or the actionable duration choice
    /// (insufficient material). `state` keeps carrying only the human message, so existing behavior/tests hold.
    private(set) var lastFailure: StoryCreationError?

    /// MVP multimodal: diagnostics from the most recent planning phase (nil until a run plans). Read for
    /// device-acceptance verification; carries NO image content.
    private(set) var lastPlanningDiagnostics: StoryPlanningDiagnostics?

    /// EditPlan Creative Freedom v2: completion class of the most recent SUCCESSFUL plan.
    /// "complete" = every creative objective satisfied; "partial" = technically valid + playable but some
    /// creative objective could not be applied. nil until a run completes (or when the backend predates v2).
    /// A partial result STILL renders as a success — this only drives an honest, concise disclosure note.
    private(set) var lastCompletion: String?
    /// A one-line, user-facing disclosure of the material unmet creative instructions on a PARTIAL success
    /// (nil for a complete success). Shown as a non-blocking note on the result, never an error.
    private(set) var lastPartialDisclosure: String?

    // Seams
    private let planner: EditPlanning
    private let jobClient: EditPlanJobClienting
    private let renderer: StoryRendering
    private let context: ModelContext

    // Optional MUSIC seam — R-c always nil; threaded into MediaEngineInputs when present.
    private let musicDirection: JSONValue?
    private let musicPlan: JSONValue?
    private let selectedMusicAssetId: String?
    private let musicAnalysis: MusicAnalysisV1?
    private let soundtrackURL: URL?
    /// Test seams for the two side effects of planning-time visual evidence. nil in production, which uses the
    /// authorized evidence fetch and the R6 resolver. Injected only by tests so the coordinator wiring can be
    /// exercised without network.
    private let evidenceFetchOverride: ((EvidenceMomentRef) async -> [AUExtractedFrame]?)?
    private let sourceRestoreOverride: (([UUID]) async -> (restored: [UUID: URL], unavailable: [UUID]))?

    /// R-d: a music selection RESOLVED by the UI (MusicPlan + chosen track + its analysis + a downloaded
    /// local soundtrack file). Set per-run via create(for:music:). When nil the pipeline runs the
    /// device-verified no-music path unchanged. The planner plans MUSIC-AWARE and the renderer mixes the
    /// soundtrack only when this is present; a music failure upstream simply leaves it nil (no-music fallback).
    struct MusicSelection {
        let musicPlanJSON: JSONValue       // frozen music_plan/1 (threaded into the planner request)
        let trackId: String                // selected Epidemic track id
        let analysisJSON: JSONValue        // frozen music_analysis/1 for the planner request
        let analysis: MusicAnalysisV1      // decoded, for the renderer's beat/highlight alignment
        let soundtrackURL: URL             // local downloaded audio file for the render
        let soundtrackRole: String         // from the plan's audio_strategy
        let nativeAudioPriority: String
        let trackTitle: String
    }
    private var pendingMusic: MusicSelection?

    // In-flight task + cancel flag + the partial output path to clean up on cancel/failure.
    private var task: Task<Void, Never>?
    private var cancelRequested = false
    private var partialRelativePath: String?

    // Remember the last request so retry() can re-run without the caller re-supplying it.
    private var lastStory: StoryModel?
    private var lastOutputFormat: String = "vertical"
    private var lastTargetSeconds: Double?
    private var lastMusic: MusicSelection?
    // Creative Revision Foundation: a per-run version-aware context + the user-selected parent version. Set
    // only on a deliberate "Create another version" (Explore). nil => an original create (behavior unchanged).
    private var pendingRevisionContext: JSONValue?
    private var pendingParentVersionId: UUID?
    private var pendingOperationType: String = "original"
    // P1-C: the effective EDITORIAL TYPE resolved ONCE at the generation-attempt boundary and owned by the
    // attempt for its whole async lifecycle. Never re-derived from mutable Story state after submission.
    // nil when the P1 flag is OFF (=> v5.2 behavior). "highlights" | "full_story".
    private var pendingEditorialType: String?
    /// True when a Create-Another-Version run was launched from the Customize sheet with directives the user
    /// typed FOR THIS operation — those directives are then folded (mode=revise) instead of a blind explore.
    /// Reset by every entry point so a one-tap Explore never inherits them.
    private var pendingDirectedByCustomize: Bool = false
    /// Diversity diagnostics from the most recent Explore run (nil otherwise) — read for device verification.
    private(set) var lastDiversity: RevisionContextBuilder.Diversity?

    /// Compose the effective revision_context sent to the planner: the per-run base context (Explore/Revise,
    /// or nil for an original create) with the Story's PERSISTED explicit Moment-reference directives + soft
    /// creative direction folded into its `directives` / `soft_direction` keys. These are the ONE-TIME Stage 2
    /// (Customize) instructions, so they are folded ONLY for the ORIGINAL create (`operationType == "original"`):
    /// a deliberate "Create Another Version" uses an explore context and a Revise supplies its own directives, so
    /// neither inherits the one-time creation-time instruction (owner test 12). A retry of the original create is
    /// still "original" and correctly re-applies them. Returns nil only when there is neither a base context nor
    /// any foldable instruction (behavior unchanged — the request is byte-identical to today).
    static func composeRevisionContext(base: JSONValue?, story: StoryModel,
                                       operationType: String = "original",
                                       directedByCustomize: Bool = false) -> JSONValue? {
        // Fold the Story's persisted Creative-Direction instructions when they belong to THIS operation:
        //  - an ORIGINAL create (the one-time Stage 2 instruction the user just entered), or
        //  - a Create-Another-Version launched FROM the Customize sheet with directives typed for this run
        //    (directedByCustomize) — "start from Moment 15, then Moment 2" must be honored, not discarded.
        // NOT folded for a one-tap "Create another version" from the Result (directedByCustomize=false) or a
        // Revise (which supplies its own directives), so a stale creation-time instruction never silently leaks
        // into an unrelated later Explore (owner test 12).
        let usesPersisted = (operationType == "original") || (operationType == "another_version" && directedByCustomize)
        let directives = usesPersisted ? ResolvedDirectives.fromWireJSON(story.creativeDirectivesJSON)?.jsonValue() : nil
        let soft: String? = {
            guard usesPersisted else { return nil }
            let t = (story.creativeDirectionText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }()
        guard directives != nil || soft != nil || base != nil else { return nil }
        // Start from the base object (or an empty revise-less object). An original create with directives only
        // uses mode "revise" so the planner reads the hard requirements as REQUIREMENTS, not an explore nudge.
        var obj: [String: JSONValue]
        if case .object(let o)? = base { obj = o } else { obj = [:] }
        if obj["mode"] == nil { obj["mode"] = .string((directives != nil || soft != nil) ? "revise" : "explore") }
        // NOTE (owner decision 2026-10-22): we DO NOT upgrade explore->revise when directives are present.
        // A directed Create Another Version must stay mode=explore — it keeps Explore's "meaningfully different
        // interpretation" objective and does NOT inherit Revise's base-plan preservation framing or continuity
        // gate. The user's structured directives + soft instruction still ride along (folded below) and are
        // enforced by the planner's directive handling (rendered as requirements) and, under EditPlan v2, by
        // the deterministic reorder + creative-intent scorer — all of which run independently of the mode. This
        // removes the former `explore -> revise` reroute that conflated "honor my pins" with "stay similar to
        // the previous version", violating the Revise vs Create-Another-Version semantics.
        // Fold the Story's persisted creation-time directives ONLY when the base context does not already carry
        // its own (a Revise run supplies its own directives from the user's revise instruction — never clobber).
        if obj["directives"] == nil, let directives { obj["directives"] = directives }
        // Fold the soft creative direction when present and the base has not supplied one.
        if obj["soft_direction"] == nil, let soft { obj["soft_direction"] = .string(soft) }
        // Duration-target PROVENANCE (owner decision 2026-10-18): the NUMERIC target length's source, tracked
        // separately from the editorial mode. A `.custom` editorial mode means the user typed an EXACT length
        // (authoritative -> user_exact); Highlights/Full are explicit EDITORIAL preferences whose numeric
        // duration is AI-recommended (-> ai_recommended), so a timing-only revise may legitimately shorten the
        // whole video below it. Absent an editorial mode we say nothing and the planner defaults to the strict
        // user_exact behavior. Never clobber a source the base context already carries.
        if obj["duration_target_source"] == nil {
            switch (story.editorialMode ?? "").lowercased() {
            case "custom":            obj["duration_target_source"] = .string("user_exact")
            case "highlights", "full": obj["duration_target_source"] = .string("ai_recommended")
            default: break
            }
        }
        return .object(obj)
    }

    /// Customize UX v2 (owner §6): the Policy-B allowed-source-set for THIS build, or nil (Policy A / inactive
    /// sequence / wrong operation => full eligible set). Reads the persisted MomentSequence and returns its
    /// selected ids ONLY when the sequence is active AND policy is .onlySelected AND this operation uses the
    /// persisted creative direction (same `usesPersisted` gate as composeRevisionContext — an undirected
    /// Explore or a Revise never inherits a stale allowed-set). The planner then cannot cite an unselected
    /// Moment because it is absent from moments[] (eligibility mechanism, not creative exclude).
    static func allowedSourceSetForBuild(story: StoryModel, operationType: String,
                                         directedByCustomize: Bool) -> Set<UUID>? {
        let usesPersisted = (operationType == "original")
            || (operationType == "another_version" && directedByCustomize)
        guard usesPersisted, let seq = MomentSequence.fromJSON(story.momentSequenceJSON) else { return nil }
        return seq.allowedSourceSet   // nil for Policy A; the selected ids for Policy B
    }

    /// Compact diagnostic tag for the submit beacon: what revision_context the device is actually sending.
    /// e.g. "revise+dir+base", "explore", or "none". Proves end-to-end whether Revise directives arrive.
    static func revisionModeTag(_ ctx: JSONValue?) -> String {
        guard case .object(let o)? = ctx else { return "none" }
        var mode = "?"
        if case .string(let m)? = o["mode"] { mode = m }
        var tag = mode
        if o["directives"] != nil { tag += "+dir" }
        if o["base_plan"] != nil { tag += "+base" }
        return tag
    }

    // Phase 2 scope-classifier readers over the revision_context JSONValue.
    /// True when the context carries at least one populated hard directive (opening/ending/include/exclude/order).
    static func revisionHasHardDirectives(_ ctx: JSONValue?) -> Bool {
        guard case .object(let o)? = ctx, case .object(let d)? = o["directives"] else { return false }
        let keys = ["opening", "ending", "must_include", "exclude", "order_after", "order_adjacent"]
        for k in keys {
            switch d[k] {
            case .some(.string(let s)) where !s.isEmpty: return true
            case .some(.array(let a)) where !a.isEmpty: return true
            default: continue
            }
        }
        return false
    }

    /// The free-text soft creative/pacing direction, or "" when absent.
    static func revisionSoftDirection(_ ctx: JSONValue?) -> String {
        guard case .object(let o)? = ctx, case .string(let s)? = o["soft_direction"] else { return "" }
        return s
    }

    /// True when the context carries the exact base EditPlan (required to edit in place and preserve edits).
    static func revisionHasBasePlan(_ ctx: JSONValue?) -> Bool {
        guard case .object(let o)? = ctx else { return false }
        if case .object(let bp)? = o["base_plan"] { return !bp.isEmpty }
        return false
    }

    init(
        planner: EditPlanning,
        renderer: StoryRendering = MediaEngineRenderer(),
        context: ModelContext,
        jobClient: EditPlanJobClienting = EditPlanJobClient(),
        musicDirection: JSONValue? = nil,
        musicPlan: JSONValue? = nil,
        selectedMusicAssetId: String? = nil,
        musicAnalysis: MusicAnalysisV1? = nil,
        soundtrackURL: URL? = nil,
        evidenceFetch: ((EvidenceMomentRef) async -> [AUExtractedFrame]?)? = nil,
        sourceRestore: (([UUID]) async -> (restored: [UUID: URL], unavailable: [UUID]))? = nil
    ) {
        self.evidenceFetchOverride = evidenceFetch
        self.sourceRestoreOverride = sourceRestore
        self.planner = planner
        self.jobClient = jobClient
        self.renderer = renderer
        self.context = context
        self.musicDirection = musicDirection
        self.musicPlan = musicPlan
        self.selectedMusicAssetId = selectedMusicAssetId
        self.musicAnalysis = musicAnalysis
        self.soundtrackURL = soundtrackURL
    }

    // MARK: - Public API

    /// Begin creating a video for `story`. Refuses a second concurrent creation
    /// (duplicate-job guard). Returns immediately; progress is observable via `state`.
    func create(for story: StoryModel, outputFormat: String = "vertical", targetSeconds: Double? = nil) {
        createWithMusic(for: story, outputFormat: outputFormat, targetSeconds: targetSeconds, music: nil)
    }

    /// R-d: begin creation with a RESOLVED music selection (or nil for no-music). The UI resolves music
    /// (MusicPlan -> candidates -> pick -> download) and hands it in; the pipeline then plans music-aware and
    /// renders with the soundtrack. A nil selection is the exact no-music path.
    func createWithMusic(for story: StoryModel, outputFormat: String = "vertical",
                         targetSeconds: Double? = nil, music: MusicSelection?) {
        guard !isCreating else { return }
        // Never re-poll a job that already ended. A Story can still carry the handle of a failed / cancelled /
        // expired job (failed before this fix, or cancelled server-side); reusing it would replay that terminal
        // state without any new planning. A job that may still be live (queued/running, or a recoverable
        // pending row) is kept so the idempotent submit + poll still recovers it.
        if Self.hasStaleTerminalJob(story, pending: fetchPending(storyId: story.id)) {
            Self.clearTerminalJobHandles(story)
            try? context.save()
        }
        // Original create (or a retry of one): clear any Explore version-context so stale context never leaks.
        pendingRevisionContext = nil
        pendingParentVersionId = nil
        pendingOperationType = "original"
        pendingDirectedByCustomize = false
        // P1-C: resolve the attempt's editorial TYPE once, here, at the Original-create boundary. Explicit
        // Story selection -> that type; no selection -> Highlights DEFAULT (never model-inferred, never derived
        // from a custom duration).
        pendingEditorialType = ResolvedEditorial.fromLegacy(story.editorialMode).typeForNewAttempt.rawValue
        beginRun(for: story, outputFormat: outputFormat, targetSeconds: targetSeconds, music: music)
    }

    /// Shared run starter used by both an original create and a deliberate another-version. Does NOT touch the
    /// Explore version-context fields, so the caller controls them (createWithMusic clears, createAnotherVersion sets).
    private func beginRun(for story: StoryModel, outputFormat: String,
                          targetSeconds: Double?, music: MusicSelection?) {
        guard !isCreating else { return }
        // Process-global single-flight: refuse if ANOTHER coordinator (a different view, or the app-level
        // recovery driver) is already running/resuming this Story — two concurrent runs would each persist a
        // GeneratedOutput and duplicate the version. Phase 5. If the claim fails we must NOT silently return
        // into a dead .idle state (the Creating screen would spin on "Getting your moments ready…" forever with
        // no failure surfaced) — surface a recoverable failure so the user gets Try again.
        guard Self.claimActive(story.id, by: self) else {
            state = .failed(message: L10n.t("A video is already being created for this Story. Please wait a moment and try again."))
            lastFailure = .alreadyCreating
            lastStory = story
            return
        }
        lastStory = story
        lastOutputFormat = outputFormat
        lastTargetSeconds = targetSeconds
        pendingMusic = music
        lastMusic = music
        isCreating = true
        cancelRequested = false
        partialRelativePath = nil
        lastFailure = nil
        Self.setKeepAwake(true, story.id)   // don't let the screen sleep mid-plan/render (sleep tears down the connection)
        beginContinuedProcessing(story.id)
        recordPreparingAttempt(story: story)
        task = Task { [weak self] in
            await self?.run(story: story, outputFormat: outputFormat, targetSeconds: targetSeconds)
        }
    }

    /// Record the attempt NOW, before the multi-second on-device evidence preparation, so an app kill during
    /// preparation leaves a resumable "preparing" row instead of nothing (dev 2026-11-13: a kill ~20 s after
    /// tapping create lost the attempt entirely). Nothing has been sent or billed yet. The operation id is minted
    /// HERE rather than after preparation so the resumed attempt submits with the SAME id: the server's
    /// idempotency then guarantees it can never run twice. An existing resumable row for the same operation (a
    /// retry of an attempt that already reached the server) is left untouched.
    private func recordPreparingAttempt(story: StoryModel) {
        if story.planOperationId == nil {
            story.planOperationId = UUID().uuidString
            try? context.save()
        }
        let opId = story.planOperationId!
        if let existing = fetchPending(storyId: story.id), existing.operationId == opId, existing.isRecoverable {
            return
        }
        upsertPending(story: story, operationId: opId, jobId: nil, phase: "preparing")
    }

    // Process-global set of Story ids with an ACTIVE run/resume, each mapped to the OWNING coordinator (weak).
    // Guards against duplicate concurrent create/resume for the same Story across coordinator instances
    // (per-view + app recovery driver). Self-healing: a claim whose owner was deallocated, or is no longer
    // actually creating, is STALE and can be stolen — otherwise a coordinator that died without its run()
    // `defer` firing (view dismissed, abnormal task teardown) would leak the id and silently brick every future
    // create for that Story (observed as an eternal "Getting your moments ready…" spinner).
    private final class ActiveClaim { weak var owner: StoryCreationCoordinator? }
    private static var activeStories: [UUID: ActiveClaim] = [:]
    /// A run that has shown no progress for this long is treated as stuck. Dev 2026-11-27: a Create on a bad
    /// network stopped advancing before it submitted a job, kept the claim all night, and every new Create and
    /// Retry for that Story was refused ("A video is already being created…") although nothing was running.
    static let staleRunAfter: TimeInterval = 10 * 60

    /// Pure rule: does an existing holder still own the Story? Only a holder that is creating AND moved recently.
    static func claimIsLive(holderIsCreating: Bool, holderLastActivity: Date, now: Date = .now) -> Bool {
        holderIsCreating && now.timeIntervalSince(holderLastActivity) < staleRunAfter
    }

    private static func claimActive(_ id: UUID, by owner: StoryCreationCoordinator) -> Bool {
        if let existing = activeStories[id], let o = existing.owner, o !== owner {
            // A live owner that is genuinely still creating AND still progressing holds the claim; refuse.
            if claimIsLive(holderIsCreating: o.isCreating, holderLastActivity: o.lastActivityAt) { return false }
            // A stuck run: cancel it so it can never persist a duplicate version later, then take over.
            if o.isCreating { o.abandonStuckRun(storyId: id) }
        }
        let claim = ActiveClaim(); claim.owner = owner
        activeStories[id] = claim
        return true
    }
    /// Releases the claim only if `owner` still holds it, so a cancelled stuck run that finishes late can never
    /// remove the claim of the run that replaced it.
    private static func releaseActive(_ id: UUID, by owner: StoryCreationCoordinator) {
        if let held = activeStories[id]?.owner, held !== owner { return }
        activeStories.removeValue(forKey: id)
    }

    /// Cancel a run that stopped making progress (stuck network await). Same path as a user cancel.
    private func abandonStuckRun(storyId: UUID) {
        let idleMin = Int(Date.now.timeIntervalSince(lastActivityAt) / 60)
        MediaEngineV1.beacon("create: stuck run replaced story=\(storyId.uuidString.prefix(8)) idle_min=\(idleMin)")
        cancelRequested = true
        task?.cancel()
    }

    /// When the current run started (drives the estimated pre-render progress of the system background task).
    @ObservationIgnored private var continuedRunStartedAt = Date()

    /// iOS 26+: ask the system to keep this run going if the user leaves or the phone locks
    /// (CreationContinuedProcessing). Best-effort; never affects the run itself.
    private func beginContinuedProcessing(_ storyId: UUID) {
        continuedRunStartedAt = Date()
        CreationContinuedProcessing.begin(storyId: storyId) { [weak self] in
            guard let self else { return 0 }
            return CreationContinuedProcessing.fraction(
                for: self.state, elapsed: Date().timeIntervalSince(self.continuedRunStartedAt))
        }
    }

    private func endContinuedProcessing(_ storyId: UUID) {
        let success: Bool
        if case .completed = state { success = true } else { success = false }
        CreationContinuedProcessing.end(storyId: storyId, success: success)
    }

    /// Keep the device awake during an active Create/Revise so a screen sleep cannot suspend the app and tear
    /// down the in-flight planning/render connection (observed as NSURLError -1005). Cleared when the run ends.
    private static func setKeepAwake(_ on: Bool, _ storyId: UUID) {
        #if canImport(UIKit)
        // Shared ownership (ScreenAwake): ending a run releases only THIS Story's claim, never another run's
        // or the camera's.
        let key = "create.coordinator.\(storyId.uuidString)"
        if on { ScreenAwake.shared.hold(key) } else { ScreenAwake.shared.release(key) }
        #endif
    }

    /// Cancel the in-flight creation: cancels the task, cleans any partial output,
    /// preserves Moments, lands in `.cancelled`.
    func cancel() {
        guard isCreating else { return }
        cancelRequested = true
        task?.cancel()
        // Also tell the backend to cancel the in-flight planning job so the worker finalizes `cancelled` and
        // cleans its staged visual evidence — otherwise a running job would keep burning model time server-side.
        if let jid = lastStory?.planJobId {
            Task { await jobClient.cancel(jobId: jid) }
        }
    }

    /// Retry after a recoverable failure. No-op unless we are in `.failed` with a remembered request.
    func retry() {
        guard case .failed = state, let story = lastStory, !isCreating else { return }
        createWithMusic(for: story, outputFormat: lastOutputFormat, targetSeconds: lastTargetSeconds, music: lastMusic)
    }

    /// Accept a SHORTER duration after an insufficient-material preflight verdict and re-run. The shorter value
    /// is passed as a per-attempt `targetSeconds` override ONLY — the Story's own CreativeIntent target
    /// (`intentTargetDurationSeconds`) is NOT mutated, so the user's original intent is preserved unless they
    /// explicitly edit it. No-op unless we are in `.failed` after an insufficient-material verdict.
    func createShorter(targetSeconds: Double) {
        guard case .failed = state, let story = lastStory, !isCreating else { return }
        guard case .insufficientMaterial = lastFailure else { return }
        createWithMusic(for: story, outputFormat: lastOutputFormat, targetSeconds: targetSeconds, music: lastMusic)
    }

    /// Create another version (Creative Revision Foundation — EXPLORE). Re-plans with a version-aware context
    /// derived from the user-SELECTED parent output (+ a bounded set of recent versions of this Story), under an
    /// explicit alternative-edit objective. ADDITIVE: a new GeneratedOutput is appended on success; the parent
    /// and all prior versions are preserved. A FRESH operation_id is minted (deliberate new execution — never a
    /// fingerprint bypass). Reuses the SAME planner/validation/render path; music + user settings preserved.
    func createAnotherVersion(for story: StoryModel, from parent: GeneratedOutputModel,
                              outputFormat: String = "vertical", targetSeconds: Double? = nil,
                              music: MusicSelection? = nil, directedByCustomize: Bool = false,
                              requestedEditorialType: EditorialType? = nil) {
        guard !isCreating else { return }
        // Phase 5: a DELIBERATE new version is a NEW operation. Abandon any stale recoverable pending op for
        // this Story first (the user chose to start over rather than resume), so there is never more than one
        // non-terminal operation -> no duplicate expensive jobs. Then mint a NEW operation_id.
        abandonPendingOperations(storyId: story.id)
        story.planOperationId = nil; story.planJobId = nil
        let recents = story.generatedOutputs.sorted { $0.createdAt > $1.createdAt }
        pendingRevisionContext = RevisionContextBuilder.explore(parent: parent, recents: recents)
        pendingParentVersionId = parent.versionId ?? parent.id
        pendingOperationType = "another_version"
        // P1-C: Explore allows type SWITCHING. Use the explicitly requested type when given; otherwise RETAIN
        // the parent output's type (all four H/F transitions supported). Directed Explore stays Explore. A
        // legacy parent with no stamped type + no request -> Highlights default.
        pendingEditorialType = (requestedEditorialType ?? parent.editorialType ?? EditorialType.defaultType).rawValue
        // When the user reached this via the Customize sheet and typed Creative Direction for THIS operation,
        // fold those directives + soft instruction onto the explore context so the planner strongly pursues
        // them (owner decision 2026-10-22: the operation STAYS mode=explore — a meaningfully-different NEW
        // version — it is NOT rerouted to revise). A one-tap "Create another version" from the Result (no
        // Customize sheet) leaves this false, so it stays a blind explore and inherits nothing.
        pendingDirectedByCustomize = directedByCustomize
        lastDiversity = nil
        beginRun(for: story, outputFormat: outputFormat, targetSeconds: targetSeconds, music: music)
    }

    /// Revise a SELECTED version with a user-directed change (Natural-Language Revision). Carries mode="revise"
    /// + the EXACT base plan + resolved hard directives + the soft request, so the planner APPLIES the change
    /// while preserving unaffected edits and the backend validates the hard directives deterministically.
    /// ADDITIVE: a new GeneratedOutput is appended; the base and all prior versions are preserved. A FRESH
    /// operation_id is minted. Reuses the SAME planner/validation/render path; music + user settings preserved.
    func reviseVersion(for story: StoryModel, base: GeneratedOutputModel,
                       directives: ResolvedDirectives, softDirection: String,
                       outputFormat: String = "vertical", targetSeconds: Double? = nil,
                       music: MusicSelection? = nil) {
        guard !isCreating else { return }
        abandonPendingOperations(storyId: story.id)
        story.planOperationId = nil; story.planJobId = nil
        pendingRevisionContext = RevisionContextBuilder.revise(base: base, directives: directives,
                                                               softDirection: softDirection)
        pendingParentVersionId = base.versionId ?? base.id
        pendingOperationType = "revision"
        pendingDirectedByCustomize = false
        // P1-C: Revise INHERITS the base output's editorial type (never re-infers). A legacy base with no
        // stamped type stays nil (preserve historical semantics — not silently Full Story).
        pendingEditorialType = base.editorialType?.rawValue
        lastDiversity = nil
        beginRun(for: story, outputFormat: outputFormat, targetSeconds: targetSeconds, music: music)
    }

    // MARK: - Pipeline

    private func run(story: StoryModel, outputFormat: String, targetSeconds: Double?) async {
        defer { isCreating = false; task = nil; Self.setKeepAwake(false, story.id); endContinuedProcessing(story.id); Self.releaseActive(story.id, by: self) }

        // ---- preparing: gather REAL persisted inputs; missing prerequisite -> honest failure ----
        state = .preparing
        // Performance timeline: one op id correlates every stage of this attempt; the stall probe measures how
        // long the main thread fails to respond (the UI freezes) and the peak memory footprint.
        RenderTiming.startOperation(story.planOperationId ?? UUID().uuidString)
        RenderTiming.emit(stage: "create_start", ms: 0, detail: "op_type=\(pendingOperationType)")
        let stallProbe = MainThreadStallProbe()
        stallProbe.start()
        defer {
            let r = stallProbe.stop()
            RenderTiming.emit(stage: "main_thread", ms: r.maxStallMs,
                              detail: "max_stall_ms=\(r.maxStallMs) stalls_over_250ms=\(r.stallsOver250) peak_mem_mb=\(r.peakMB)")
        }
        let tRun = RenderTiming.begin("create_total")
        let tReq = RenderTiming.begin("build_request")
        let build: EditPlanRequestBuilder.Build
        do {
            // Imported My Music has no backend MusicPlan — its selection carries an empty music_plan object.
            // Pass nil to the planner in that case so the edit is planned like the parity/no-music path; the
            // imported soundtrack is a render-time overlay (the renderer uses soundtrackURL, not the plan).
            let planForBuilder: JSONValue? = {
                guard let p = pendingMusic?.musicPlanJSON else { return nil }
                if case .object(let o) = p, o.isEmpty { return nil }
                return p
            }()
            let assetIdForBuilder = pendingMusic?.trackId.hasPrefix("mymusic:") == true ? nil : pendingMusic?.trackId
            // Customize UX v2 (owner §6): Policy B ("use only selected Moments") restricts the planner payload
            // to the arranged set via the existing eligibility mechanism — NOT creative exclude. Apply it ONLY
            // for operations that use the persisted creative direction (original, or another_version directed
            // from Customize), mirroring composeRevisionContext's usesPersisted gate, so a one-tap Explore or a
            // Revise never inherits a stale allowed-set. Policy A / inactive sequence => nil => full set.
            let allowedSourceSet = Self.allowedSourceSetForBuild(
                story: story, operationType: pendingOperationType,
                directedByCustomize: pendingDirectedByCustomize)
            build = try EditPlanRequestBuilder.build(
                story: story, context: context, targetSeconds: targetSeconds, outputFormat: outputFormat,
                musicPlan: planForBuilder,
                musicAssetId: assetIdForBuilder,
                musicAnalysis: planForBuilder == nil ? nil : pendingMusic?.analysisJSON,
                revisionContext: Self.composeRevisionContext(base: pendingRevisionContext, story: story,
                                                             operationType: pendingOperationType,
                                                             directedByCustomize: pendingDirectedByCustomize),
                editorialType: pendingEditorialType,
                allowedSourceSet: allowedSourceSet)
        } catch let e as EditPlanRequestBuilder.BuildError {
            return finishFailed(.missingPrerequisite(e.errorDescription ?? L10n.t("Missing prerequisites for creation.")))
        } catch {
            return finishFailed(.missingPrerequisite(L10n.t("Couldn't assemble the creation request: \(String(describing: error))")))
        }
        tReq.end("moments=\(build.includedMedia.count)")
        if cancelRequested { return finishCancelled() }

        // ---- feasibility preflight: deterministic, BEFORE the planner. If the material can't reach the
        // target's lower tolerance bound, DON'T call Opus with an impossible target — surface an actionable
        // duration choice (shorter Story / keep shooting). Uses the SAME request.moments the planner would get. ----
        if let target = build.resolvedTargetSeconds {
            switch DurationFeasibility.evaluate(materials: build.materials, targetSeconds: target) {
            case .feasible:
                break   // proceed to planning
            case .shorterPossible(let achievable, let suggested, let requested):
                return finishFailed(.insufficientMaterial(achievable: achievable, requested: requested, suggested: suggested))
            case .insufficient(let achievable, let requested):
                return finishFailed(.insufficientMaterial(achievable: achievable, requested: requested, suggested: nil))
            }
        }
        if cancelRequested { return finishCancelled() }

        // ---- planning: call the Edit Planner; typed failures -> failed; NEVER fabricate a montage ----
        state = .planning
        var plan: EditPlanV2
        let requested = story.effectiveEditingApproach
        // Phase 2 — revision scope routing. For a REVISE, the amount of planning is decided by the actual
        // change scope, not by requested.requiresMultimodal alone: a targeted change (pacing tweak, single-shot
        // swap, localized edit) runs text-light (no contact sheets) over the exact base plan, preserving
        // unaffected edits; only a BROAD "rebuild" reinterpretation sends the full multimodal payload. A visual
        // ask ("most beautiful shot") stays targeted but DOES carry images. Non-revise ops are unchanged.
        let isRevise = (pendingOperationType == "revision")
        let reviseScope: RevisionScope? = isRevise
            ? RevisionScopeClassifier.classify(
                hasHardDirectives: Self.revisionHasHardDirectives(pendingRevisionContext),
                softDirection: Self.revisionSoftDirection(pendingRevisionContext),
                hasBasePlan: Self.revisionHasBasePlan(pendingRevisionContext))
            : nil
        let wantMultimodal: Bool = {
            let base = requested.requiresMultimodal
            guard base, let scope = reviseScope else { return base }
            return scope.sendsSheets   // targeted text-light revise -> no sheets; full/visual -> sheets
        }()
        do {
            // ---- ASYNC Edit Planning (Phase 2): submit a job, poll to completion. Removes the ~120s App
            // Runner ceiling; the worker runs the SAME core. BOTH approaches use this one path. ----
            // Build visual evidence for visual_first (unchanged budget preflight); text-only sends no sheets.
            var sheets: [MomentContactSheet] = []
            var budgetDiag = (tier: "text_only", applied: [String](), textOnly: 0, imageBytes: 0)
            // P0 evidence accounting — per-Moment sheet-miss reasons + the R6-unrestorable set, collected so the
            // coordinator can assemble a reconciling census. Empty on a text-only (Storytelling) run.
            var sheetMissReasons: [String: SheetMissReason] = [:]
            var restoreUnavailableIds: [String] = []
            // RESUME OF A SUBMITTED JOB: the job already exists server-side and only needs polling. Visual
            // evidence is used for the SUBMIT payload only, so building it again here is pure waste — and for a
            // large Story it is slow enough (one decode pass per clip) that a resumed run never reached the poll:
            // prod 2026-12-04, a plan finished at 23:21 was never fetched because every reopen re-ran frame
            // extraction for 118 clips and the app was left before it ended. Skip it; the rare stale-job (404)
            // path below then fails honestly instead of resubmitting without the original evidence.
            let resumingSubmittedJob = story.planJobId != nil
            if resumingSubmittedJob {
                MediaEngineV1.beacon("editplan-job: resume job=\(story.planJobId!.prefix(8)) -> skip evidence prep, poll only")
            }
            if wantMultimodal && !resumingSubmittedJob {
                // P1-F: build planning-time visual evidence for EVERY eligible Moment — local OR cloud-only —
                // through VisualEvidencePreparation (cache -> restore+extract -> truthful none), all under ONE
                // MultimodalVisualBudget. A valid cache hit needs no source video, so an evicted original is
                // neither restored nor re-extracted for planning; only cache MISSES are restored (R6) when their
                // bytes are not local. Render-time restoration is separate and unchanged. Standard behavior
                // (no feature flag): any miss/validation/transport failure is a silent fallback.
                //
                // `build.includedMedia` is the LOCAL set, so it must not decide who gets evidence: that is
                // `build.eligibility.eligibleIds` (AU + positive duration + renderable local-or-cloud source).
                //
                // The selection rule follows THIS attempt's editorial type (Original/Revise/Explore resolve it
                // into pendingEditorialType), not the Story's legacy default seed.
                let evVideoType = EvidenceVideoType.forAttempt(editorialType: pendingEditorialType,
                                                               legacyStoryMode: story.editorialMode)
                let eligibleSet = Set(build.eligibility.eligibleIds)
                let eligibleMoments = story.moments
                    .filter { eligibleSet.contains($0.id) }
                    .sorted { $0.createdAt < $1.createdAt }
                let momentById = Dictionary(eligibleMoments.map { ($0.id, $0) }) { a, _ in a }
                let tRefs = RenderTiming.begin("evidence_refs")
                let refs: [EvidenceMomentRef] = eligibleMoments.map { m in
                    let cand = Self.editorialCandidates(for: m.id, context: context)
                    return EvidenceMomentRef(
                        momentId: m.id,
                        durationSeconds: MomentResolver.plannerDuration(for: m),
                        usefulSegmentCount: build.auUsefulRanges[m.id.uuidString.lowercased()]?.count ?? 0,
                        guidance: EditorialFrameGuidance(videoType: evVideoType, visual: cand.visual,
                                                         narrative: cand.narrative, events: cand.events))
                }
                tRefs.end("moments=\(refs.count)")
                let tPrep = RenderTiming.begin("evidence_prepare")
                let localMediaById = Dictionary(build.includedMedia.map { ($0.momentId, $0) }) { a, _ in a }
                let prepared = await VisualEvidencePreparation.prepare(
                    moments: refs,
                    localURL: { id in
                        guard let md = localMediaById[id],
                              MediaStore.shared.fileExists(relativePath: md.relativePath) else { return nil }
                        return MediaStore.shared.absoluteURL(for: md.relativePath)
                    },
                    fetchCachedFrames: { ref in
                        if let f = self.evidenceFetchOverride { return await f(ref) }
                        // A not-backed-up clip can still reuse its AU frames when its local file is unchanged.
                        let local = localMediaById[ref.momentId].flatMap { md in
                            MediaStore.shared.fileExists(relativePath: md.relativePath)
                                ? MediaStore.shared.absoluteURL(for: md.relativePath) : nil
                        }
                        return await AUEvidenceCacheHit.fetchFrames(momentId: ref.momentId, localSourceURL: local)
                    },
                    restoreSources: { ids in
                        if let r = self.sourceRestoreOverride { return await r(ids) }
                        let restored = await MomentResolver.resolveEnsuringLocal(
                            moments: ids.compactMap { momentById[$0] }, context: context,
                            activeOwner: AuthStore.shared?.storyUserId,
                            token: { await AuthStore.shared?.validAccessToken() },
                            onProgress: { [weak self] done, total in
                                self?.planningSubstatus = L10n.t("Downloading your clips (\(min(done + 1, total)) of \(total))…")
                            })
                        var urls: [UUID: URL] = [:]
                        for md in restored.media where ids.contains(md.momentId) {
                            urls[md.momentId] = MediaStore.shared.absoluteURL(for: md.relativePath)
                        }
                        return (urls, restored.unavailable.map { $0.momentId })
                    })
                tPrep.end("eligible=\(prepared.eligibleCount) cacheHit=\(prepared.cacheHitCount) sheets=\(prepared.sheets.count) bytes=\(prepared.budget.totalImageBytes)")
                sheets = prepared.sheets
                sheetMissReasons = prepared.sheetMissReasons
                restoreUnavailableIds = prepared.restoreUnavailableIds
                // textOnly = eligible Moments that reached the planner without a sheet (includes unrestorable).
                budgetDiag = (prepared.budget.selectedTier, prepared.budget.appliedSteps,
                              prepared.eligibleCount - prepared.sheets.count, prepared.budget.totalImageBytes)
                // Privacy-safe counts only (no ids/content). A missing beacon is NOT evidence reuse is off.
                MediaEngineV1.beacon("evidence prep: eligible=\(prepared.eligibleCount) cacheHit=\(prepared.cacheHitCount) "
                    + "cacheMiss=\(prepared.cacheMissCount) restored=\(prepared.restoredCount) "
                    + "unavailable=\(prepared.restoreUnavailableIds.count) sheets=\(prepared.sheets.count) "
                    + "guided=\(prepared.guidedCount) uniform=\(prepared.uniformCount) "
                    + "tier=\(prepared.budget.selectedTier) wireBytes=\(prepared.wireBytes) "
                    + "eventsCovered=\(prepared.coverage.eventsCovered)/\(prepared.coverage.eventsTotal) "
                    + "visualCovered=\(prepared.coverage.visualCovered)/\(prepared.coverage.visualTotal) "
                    + "policy=\(EvidenceFrameMapper.policyVersion)")
            }
            // operation_id = idempotency key. Persist BEFORE submit so a crash/restart/retry/dup-tap reuses the
            // SAME job (no duplicate inference). Reuse the Story's existing id on recovery; mint one otherwise.
            if story.planOperationId == nil {
                story.planOperationId = UUID().uuidString
                try? context.save()
            }
            let opId = story.planOperationId!
            let brief = wantMultimodal ? StoryMultimodalPlanning.creativeBrief : nil
            // Phase 4 latency: critique roughly DOUBLES model calls (plan -> critique -> revise). For a
            // deliberate "Create Another Version" (Explore) the default is now ONE multimodal planning call —
            // critique is CONDITIONAL, not automatic — while the ORIGINAL create keeps its existing gated
            // behavior. Images, prior-version context/diversity, mandatory deterministic validation and the
            // worker's bounded repair are all preserved; only the automatic critique pass is dropped for
            // Explore (Explore always plans in ONE call; there is no switch to turn the critique on for it).
            let critique: Bool = StoryMultimodalPlanning.critiqueApplies(
                wantMultimodal: wantMultimodal, critiqueEnabled: StoryMultimodalPlanning.critiqueRevisionEnabled,
                isExplore: pendingOperationType == "another_version", reviseScope: reviseScope)

            // P0 EVIDENCE ACCOUNTING — assemble the reconciling census (stages 1-10) from the eligibility
            // census (build) + the visual-budget miss reasons + the R6-unrestorable set, plus build provenance.
            // Privacy-safe (counts + reason buckets + opaque ids). Passed as multipart diagnostics so the worker
            // persists them on the job item (surviving staged-payload cleanup). Device owns 1-10; worker 11-12.
            let evidenceAccounting = Self.assembleEvidenceAccounting(
                build: build, wantMultimodal: wantMultimodal,
                sheetedIds: Set(sheets.map { $0.momentId.uuidString.lowercased() }),
                sheetMissReasons: sheetMissReasons, restoreUnavailableIds: Set(restoreUnavailableIds))
            let provenance = BuildProvenance.current(
                requestedApproach: requested.rawValue,
                multimodalEnabled: true,
                extractionPolicy: MomentFrameExtractor.extractionPolicy)
            MediaEngineV1.beacon("evidence-accounting reconciles=\(evidenceAccounting.reconciles) "
                + "linked=\(evidenceAccounting.linkedCount) eligible=\(evidenceAccounting.eligibleCount) "
                + "sheeted=\(evidenceAccounting.sheetedCount) missing=\(evidenceAccounting.missingSheetCount) "
                + "sha=\(provenance.commitSHA) extract=\(provenance.extractionPolicy) select=\(provenance.selectionPolicy)")
            let evidenceDict = evidenceAccounting.asRequestDictionary()
            let provenanceDict = provenance.asRequestDictionary()

            // Submit (or recover an in-flight job_id). Submit is IDEMPOTENT on operation_id, so a transport
            // error (e.g. the screen slept and iOS tore down the connection: NSURLError -1005) is safe to retry
            // with the SAME opId — the server either creates the job or returns the one it already made. We
            // retry a couple of times with a short backoff before giving up, so a brief suspension does not lose
            // a revision whose job is already running server-side.
            let jobId: String
            let reusedExistingJob: Bool
            if let existing = story.planJobId {
                jobId = existing   // recovery: a job was already submitted for this attempt
                reusedExistingJob = true
            } else {
                reusedExistingJob = false
                var submitted: String? = nil
                var lastErr: Error? = nil
                // LOST-REPLY RECOVERY: encode once, keep the exact bytes on device and durably record the attempt
                // (phase "submitting", no job id yet) BEFORE the POST. A reply lost to a dropped connection, a
                // locked screen or a killed app is then recoverable: the retries below and any later resume
                // re-send these SAME bytes, which the server matches to the SAME job (deterministic job id +
                // payload fingerprint) — never a second inference.
                let tEnc = RenderTiming.begin("encode_request")
                let prepared = jobClient.prepareSubmit(build.request, operationId: opId, owner: "dev",
                                                       approach: requested, sheets: sheets,
                                                       creativeBrief: brief, critiqueRevision: critique,
                                                       evidenceAccounting: evidenceDict,
                                                       buildProvenance: provenanceDict)
                tEnc.end()
                if let prepared {
                    PendingJobSubmitStore.save(prepared, operationId: opId)
                    upsertPending(story: story, operationId: opId, jobId: nil, phase: "submitting",
                                  jobStatus: nil, fingerprint: Self.fingerprint(
                                    for: build.includedMedia.map(\.momentId), story: story))
                }
                let tSubmit = RenderTiming.begin("submit_job")
                for attempt in 0..<3 {
                    if cancelRequested { return finishCancelled() }
                    do {
                        if let prepared {
                            submitted = try await jobClient.submitPrepared(prepared)
                        } else {
                            submitted = try await jobClient.submit(build.request, operationId: opId, owner: "dev",
                                                                   approach: requested, sheets: sheets,
                                                                   creativeBrief: brief, critiqueRevision: critique,
                                                                   evidenceAccounting: evidenceDict,
                                                                   buildProvenance: provenanceDict)
                        }
                        break
                    } catch let EditPlanJobError.transport(underlying) {
                        // A user cancel surfaces as NSURLError -999 — not retryable, it IS a cancellation.
                        if cancelRequested || (underlying as NSError).code == NSURLErrorCancelled {
                            return finishCancelled()
                        }
                        lastErr = underlying
                        MediaEngineV1.beacon("editplan-job: submit transport retry \(attempt + 1) "
                            + "code=\((underlying as NSError).code)")
                        try? await Task.sleep(nanoseconds: UInt64(600_000_000 * (attempt + 1)))  // 0.6s,1.2s
                    }
                }
                tSubmit.end("ok=\(submitted != nil)")
                guard let jid = submitted else {
                    // Keep the cached bytes + "submitting" row: the job may exist server-side (the reply was
                    // lost), and reopening the Story resumes it by re-sending the same bytes.
                    let reason = lastErr.map { String(describing: $0) } ?? "submit failed"
                    return finishFailed(.planTransport(reason))
                }
                jobId = jid
                PendingJobSubmitStore.remove(operationId: opId)   // job id known — the bytes are no longer needed
                story.planJobId = jobId; story.planJobStatus = "queued"; try? context.save()
            }
            // Phase 1: durably record this unfinished operation NOW (job handle known) so a background/suspend/
            // force-quit between here and completion is recoverable WITHOUT re-inference. Reuses opId as the
            // idempotency key; a resume reuses this row's jobId, never a new submit.
            upsertPending(story: story, operationId: opId, jobId: jobId, phase: "planning",
                          jobStatus: story.planJobStatus, fingerprint: Self.fingerprint(
                            for: build.includedMedia.map(\.momentId), story: story))
            MediaEngineV1.beacon("editplan-job: submit req=\(requested.rawValue) sheets=\(sheets.count) "
                + "critique=\(critique) job=\(jobId.prefix(8)) "
                + "rev=\(Self.revisionModeTag(build.request.revisionContext)) "
                + "music=\(pendingMusic?.trackId.prefix(10) ?? "none") op=\(pendingOperationType)")

            // Poll to terminal (bounded backoff; transport errors don't end the poll; cancel stops it).
            // STALE-JOB RECOVERY: a REUSED persisted job_id can be gone server-side (expired / pruned / a
            // different container) -> the GET 404s. Rather than dead-ending on "unexpected status 404", clear
            // the stale handle and submit ONE fresh job for the same operation_id (idempotent), then poll that.
            var activeJobId = jobId
            var final: EditPlanJobState
            let tPoll = RenderTiming.begin("plan_poll")
            do {
                final = try await pollWithStatusUpdates(jobId: activeJobId, story: story)
            } catch EditPlanJobError.badStatus(404) where reusedExistingJob {
                if cancelRequested { return finishCancelled() }
                if resumingSubmittedJob && wantMultimodal {
                    // Evidence was skipped for this resume, so a resubmit would plan text-only under the SAME
                    // operation id. End this attempt instead; Try again starts a fresh, fully prepared one.
                    MediaEngineV1.beacon("editplan-job: reused job \(activeJobId.prefix(8)) is GONE (404) on resume -> end attempt")
                    story.planJobId = nil; story.planJobStatus = nil; story.planOperationId = nil
                    abandonPendingOperations(storyId: story.id)
                    return finishFailed(.planUnavailable)
                }
                MediaEngineV1.beacon("editplan-job: reused job \(activeJobId.prefix(8)) is GONE (404) -> resubmitting fresh for op=\(opId.prefix(8))")
                story.planJobId = nil; story.planJobStatus = nil; try? context.save()
                do {
                    let fresh = try await jobClient.submit(build.request, operationId: opId, owner: "dev",
                                                           approach: requested, sheets: sheets,
                                                           creativeBrief: brief, critiqueRevision: critique,
                                                           evidenceAccounting: evidenceDict,
                                                           buildProvenance: provenanceDict)
                    activeJobId = fresh
                    story.planJobId = fresh; story.planJobStatus = "queued"; try? context.save()
                    upsertPending(story: story, operationId: opId, jobId: fresh, phase: "planning",
                                  jobStatus: "queued", fingerprint: Self.fingerprint(
                                    for: build.includedMedia.map(\.momentId), story: story))
                    final = try await pollWithStatusUpdates(jobId: activeJobId, story: story)
                } catch let EditPlanJobError.transport(underlying) {
                    if cancelRequested || (underlying as NSError).code == NSURLErrorCancelled { return finishCancelled() }
                    return finishFailed(.planTransport(String(describing: underlying)))
                }
            }

            tPoll.end("status=\(final.status.rawValue) status_reads=\(pollStatusReads) sheets=\(Int(final.diagnostics?["sheet_count"]?.doubleValue ?? 0))")
            switch final.status {
            case .completed:
                guard let p = final.plan else { return finishFailed(.planUnavailable) }
                plan = p
                let actualRaw = (final.diagnostics?["planning_mode"]?.stringValue == "multimodal")
                    ? EditingApproach.visualFirst : .storytelling
                lastPlanningDiagnostics = StoryPlanningDiagnostics(
                    usedMultimodal: actualRaw == .visualFirst,
                    sheetCount: Int(final.diagnostics?["sheet_count"]?.doubleValue ?? 0),
                    imageBytes: budgetDiag.imageBytes, momentsTextOnly: budgetDiag.textOnly,
                    selectedTier: budgetDiag.tier, appliedSteps: budgetDiag.applied,
                    fallbackReason: nil, creativeBriefVersion: StoryMultimodalPlanning.creativeBriefVersion,
                    requestedApproach: requested, actualApproach: actualRaw)
                // EditPlan v2: capture the completion class + honest partial-success disclosure (if any).
                // Absent on a pre-v2 backend -> lastCompletion stays nil and nothing is shown (success as before).
                lastCompletion = final.diagnostics?["completion"]?.stringValue
                lastPartialDisclosure = (lastCompletion == "partial")
                    ? final.diagnostics?["partial_disclosure"]?.stringValue
                    : nil
                story.planJobStatus = "completed"; try? context.save()
                // Phase 3: durably persist the completed, validated-on-fetch plan at plan_ready BEFORE
                // rendering, so a force-quit during render resumes from the saved plan (no re-poll/re-inference).
                let planJSON = (try? StoryContractCoding.encoder().encode(p)).flatMap { String(data: $0, encoding: .utf8) }
                upsertPending(story: story, operationId: story.planOperationId ?? "", jobId: activeJobId,
                              phase: "plan_ready", jobStatus: "completed", planJSON: planJSON)
            case .failed:
                // Distinguish the failure classes for honest UX (Phase 3). Issue 2: invalid_after_repair is
                // only a USER directive-conflict when the request actually carried HARD directives
                // (opening/ending/include/exclude/order). Without them it is an honest PLANNER/technical failure
                // (bounded retry), never labeled as "your instruction excluded too much".
                markPendingFailed(story: story, category: final.failure?.rawValue)
                // The job is terminal server-side. Drop its handles so the next Create / Try again mints a NEW
                // operation and submits a NEW job, instead of re-polling this failed one and replaying its
                // failure with no new planning (dev 2026-11-18, job ad458f5b). The abandoned pending row already
                // keeps app-level recovery from resuming it, so this cannot reopen the resume loop.
                Self.clearTerminalJobHandles(story)
                try? context.save()
                switch final.failure {
                case .materialInfeasible: return finishFailed(.planInfeasible(final.failureDetail ?? "material"))
                case .preservationViolation:
                    // Phase 2: distinct from material-infeasible — do NOT prepend the duration "can't fill the
                    // target" copy. The revise would change clips the user did not ask to change; version kept.
                    return finishFailed(.preservationViolation(final.failureDetail ?? ""))
                case .invalidAfterRepair:
                    let hadDirectives = Self.revisionHasHardDirectives(build.request.revisionContext)
                    if hadDirectives {
                        return finishFailed(.directivesUnsatisfiable(final.failureDetail ?? ""))
                    }
                    // No proven directive conflict -> truthful technical failure (bounded retry allowed).
                    return finishFailed(.invalidPlanOutput(final.failureDetail ?? ""))
                case .unsupportedOperation: return finishFailed(.unsupportedOperation(final.failureDetail ?? ""))
                case .providerExhausted:  return finishFailed(.planUnavailable)   // quota — try later
                // A lost-reply resend adopted a job the server had REFUSED at submit: show the upgrade / limit
                // screen, never a generic "try again" (the job body carries no typed code, so the copy is generic).
                case .billingDenied:
                    return finishFailed(.entitlementDenied(BillingDenial(code: .unknown, action: "subscribe",
                                                                         videosRemaining: nil, momentsRemaining: nil)))
                case .quotaDenied:         return finishFailed(.quotaDenied(L10n.t("You've reached a usage limit.")))
                default:                   return finishFailed(.planUnavailable)
                }
            case .cancelled:
                return finishCancelled()
            case .expired, .queued, .running, .cancelRequested:
                return finishFailed(.planTransport("planning did not complete (status \(final.status.rawValue))"))
            }
        } catch is CancellationError {
            return finishCancelled()
        } catch is CancellationError {
            return finishCancelled()
        } catch EditPlanJobError.conflict {
            if cancelRequested { return finishCancelled() }
            return finishFailed(.planTransport("this Story is already being created"))
        } catch let EditPlanJobError.quotaExceeded(scope, _) {
            // Enforce-mode allowance cap (429). Honest, scope-specific message; NOT a retry.
            // The server definitively REFUSED this operation: end it so no "Creating…" banner lingers (see below).
            endRefusedOperation(story: story, category: Self.refusedCategoryQuota)
            if cancelRequested { return finishCancelled() }
            return finishFailed(.quotaDenied(EditPlanJobError.quotaExceeded(scope: scope, retryAfter: nil).errorDescription ?? "You've reached a usage limit."))
        } catch let EditPlanJobError.entitlementDenied(denial) {
            // Billing V1 (402): allowance/trial/subscription. The UI opens the upgrade or allowance screen; never a retry.
            // Billing V2 device fix (dev 2026-11-21, job 2e057035): the pre-submit "submitting" row kept its cached
            // bytes after the 402, so the Story screen showed "Creating…" forever and disabled Another Version.
            endRefusedOperation(story: story, category: Self.refusedCategoryBilling)
            if cancelRequested { return finishCancelled() }
            return finishFailed(.entitlementDenied(denial))
        } catch EditPlanJobError.busy {
            // Billing V2: temporary capacity (active jobs / shared breaker / rate limit). Retryable, never "out of credits".
            if cancelRequested { return finishCancelled() }
            return finishFailed(.capacityBusy)
        } catch EditPlanJobError.quotaStoreUnavailable {
            // Accounting-store outage (503). Transient — the user may try again shortly (retryable, Billing V2).
            if cancelRequested { return finishCancelled() }
            return finishFailed(.capacityBusy)
        } catch EditPlanJobError.pollTimeout {
            if cancelRequested { return finishCancelled() }
            // The job may still be running server-side — do NOT lose it; the Story keeps its job_id for reopen.
            return finishFailed(.planTransport("still working — reopen to continue"))
        } catch let EditPlanJobError.transport(underlying) {
            // A user cancel aborts the in-flight URLSession task with NSURLError -999 "cancelled" — that is a
            // CANCELLATION, not a failure. Land in .cancelled (-> Story Home), never the error screen.
            if cancelRequested || (underlying as NSError).code == NSURLErrorCancelled {
                return finishCancelled()
            }
            return finishFailed(.planTransport(String(describing: underlying)))
        } catch EditPlanJobError.badStatus(let code) {
            if cancelRequested { return finishCancelled() }
            return finishFailed(.planTransport("unexpected status \(code)"))
        } catch EditPlanJobError.decoding(let underlying) {
            if cancelRequested { return finishCancelled() }
            return finishFailed(.planTransport("couldn't read the plan: \(underlying)"))
        } catch {
            if cancelRequested || (error as NSError).code == NSURLErrorCancelled {
                return finishCancelled()
            }
            return finishFailed(.planTransport(String(describing: error)))
        }
        if cancelRequested { return finishCancelled() }

        // ---- PRE-RENDER RESTORE (Phase 2, owner req): the planner is now CLOUD-AWARE and may SELECT a Moment
        // whose original bytes are not on this device (it was eligible via synced AU + cloud duration). The
        // renderer DOES need the bytes, so restore (R6) the originals for exactly the Moments the plan selected
        // BEFORE validating/resolving — never a bulk download, only the chosen set. A Moment that cannot be
        // restored is reported by validate() below as an unresolved asset (honest failure), never a silent skip.
        let tRestore = RenderTiming.begin("pre_render_restore")
        let selectedAssetIds = Set(plan.segments.map { $0.assetId.lowercased() })
        let selectedMoments = story.moments.filter { selectedAssetIds.contains($0.id.uuidString.lowercased()) }
        let restoreResult = await MomentResolver.resolveEnsuringLocal(
            moments: selectedMoments, context: context,
            activeOwner: AuthStore.shared?.storyUserId,
            token: { await AuthStore.shared?.validAccessToken() },
            onProgress: { [weak self] done, total in
                // Honest sub-line while cloud-only originals download before rendering.
                self?.planningSubstatus = L10n.t("Downloading your clips (\(min(done + 1, total)) of \(total))…")
            })
        // The render media set = whatever is now LOCAL for the selected Moments (post-restore), unioned with
        // build.includedMedia (Moments that were already local). Keyed by id so there are no duplicates.
        var renderMediaById = Dictionary(build.includedMedia.map { ($0.momentId, $0) }) { a, _ in a }
        for md in restoreResult.media { renderMediaById[md.momentId] = md }
        let renderMedia = Array(renderMediaById.values)
        tRestore.end("selected=\(selectedMoments.count)")
        if !restoreResult.unavailable.isEmpty {
            MediaEngineV1.beacon("pre-render restore: \(restoreResult.unavailable.count) selected Moment(s) could not be restored")
        }

        // ---- validating: deterministic, BEFORE AVFoundation; renderer never runs on an invalid plan ----
        planningSubstatus = nil   // planning is done; drop the backend-status sub-line
        state = .validating
        let tValidate = RenderTiming.begin("validate_plan")
        let resolver = MomentResolver.urlResolver(for: renderMedia)
        if let reason = Self.validate(plan: plan, resolver: resolver, includedMedia: renderMedia) {
            tValidate.end("ok=false")
            return finishFailed(.invalidPlan(reason))
        }
        tValidate.end("ok=true segments=\(plan.segments.count)")
        if cancelRequested { return finishCancelled() }

        // ---- creative refinement (V2-b) is NOT part of the standard path (perf milestone, 2026-11-18) ----
        // The validated planner plan renders as-is. The V2-b pass (CreativeRefinementV2b) cost 283 s for 56
        // shots on device (~2,400 synchronous AVFoundation probes on the main actor), it is not needed for
        // correctness (validate() above already proved the plan executable), and because it moved source
        // in/out while keeping output_duration it silently retimed shots (span != output -> scaleTimeRange).
        // The engine and its unit tests are kept as an optional quality experiment; re-adding it requires a
        // bounded, off-main-actor implementation and an owner decision.

        // ---- rendering: real renderer with progress + cancel flag (music seam threaded) ----
        state = .rendering(progress: 0)
        // Phase 3: mark rendering durably so a force-quit mid-render resumes from the saved plan (not a re-plan).
        markPendingRendering(story: story)
        let effectiveSoundtrack = pendingMusic?.soundtrackURL ?? soundtrackURL
        // Music diagnostic breadcrumb: why does the final video have (or lack) music? Records whether a
        // soundtrack URL reached the renderer and whether that local file actually has bytes — so a silent
        // output is diagnosable on device (StoryCreativeRefinement.lastMusicNote) instead of guessed.
        if let u = effectiveSoundtrack {
            let sz = (try? FileManager.default.attributesOfItem(atPath: u.path)[.size] as? Int) ?? nil
            StoryCreativeRefinement.lastMusicNote =
                "soundtrack URL present: \(u.lastPathComponent); file bytes=\(sz.map(String.init) ?? "MISSING/unreadable"); role=\(pendingMusic?.soundtrackRole ?? "-") priority=\(pendingMusic?.nativeAudioPriority ?? "-")"
        } else {
            StoryCreativeRefinement.lastMusicNote = "NO soundtrack URL reached the renderer (pendingMusic=\(pendingMusic == nil ? "nil" : "set")) -> no-music render"
        }
        let inputs = MediaEngineInputs(
            plan: plan,
            resolveMomentURL: resolver,
            soundtrackURL: effectiveSoundtrack,                            // R-d: resolved local audio; else nil (no-music)
            musicAnalysis: pendingMusic?.analysis ?? musicAnalysis,         // R-d: selected-track analysis; else nil
            soundtrackRole: pendingMusic?.soundtrackRole ?? "supportive",
            nativeAudioPriority: pendingMusic?.nativeAudioPriority ?? "selective")

        let result: RenderResult
        do {
            result = try await renderer.render(
                inputs,
                progress: { [weak self] p in
                    Task { @MainActor in
                        guard let self else { return }
                        if case .rendering = self.state { self.state = .rendering(progress: Double(p)) }
                    }
                },
                shouldCancel: { [weak self] in self?.cancelRequested ?? false })
        } catch {
            if cancelRequested { return finishCancelled() }
            return finishFailed(.renderFailed(String(describing: error)))
        }
        if cancelRequested {
            // Cancelled after a successful export: clean the just-produced file.
            cleanup(relative: result.relativePath)
            return finishCancelled()
        }

        // ---- completed: persist a REAL GeneratedOutputModel; do NOT overwrite a prior success until now ----
        // Creative Revision Foundation: for an Explore run, record how different this plan is from the
        // user-selected parent (deterministic; human judgment decides worth). near_identical is the signal the
        // UI uses to AVOID silently presenting a basically-identical edit as a creative alternative.
        if pendingOperationType == "another_version", let parentId = pendingParentVersionId,
           let parent = story.generatedOutputs.first(where: { ($0.versionId ?? $0.id) == parentId }) {
            lastDiversity = RevisionContextBuilder.diversity(parent: parent, newPlan: plan)
        }

        let tPersist = RenderTiming.begin("persist_output")
        let output = persist(result: result, plan: plan, story: story, build: build)
        tPersist.end()
        // The attempt is done — clear the in-flight job handles so a reopened completed Story never re-polls.
        // (A deliberate new version mints a fresh operation_id on its next create.)
        story.planOperationId = nil; story.planJobId = nil; story.planJobStatus = "completed"
        // Phase 3 exactly-once: the output is persisted -> finalize (delete) the pending op so no
        // foreground/reopen can ever re-render this plan into a duplicate version.
        finalizePending(story: story)
        try? context.save()
        state = .completed(output)
        tRun.end("segments=\(plan.segments.count)")
    }

    // MARK: - Deterministic validator (pre-AVFoundation)

    /// Poll one job to terminal, mirroring its status into the Story + pending row + planning sub-line. Shared
    /// by the initial poll and the stale-job re-submit recovery.
    /// Successful status reads during the current plan poll (performance timeline only).
    @ObservationIgnored private var pollStatusReads = 0

    private func pollWithStatusUpdates(jobId: String, story: StoryModel) async throws -> EditPlanJobState {
        pollStatusReads = 0
        return try await jobClient.pollUntilTerminal(
            jobId: jobId, maxSeconds: 900,
            shouldCancel: { [weak self] in self?.cancelRequested ?? false },
            onState: { [weak self] st in
                self?.pollStatusReads += 1
                story.planJobStatus = st.status.rawValue
                self?.updatePendingStatus(story: story, jobStatus: st.status.rawValue)
                self?.planningSubstatus = {
                    switch st.status {
                    case .queued:           return L10n.t("Queued for planning…")
                    case .running:          return L10n.t("Planning your Story…")
                    case .cancelRequested:  return L10n.t("Cancelling…")
                    default:                return nil
                    }
                }()
            })
    }

    /// Validate a plan WITHOUT AVFoundation. Returns a human reason on the FIRST failure, or nil if valid.
    /// Checks: feasible flag; every referenced Moment resolves to a local file; source ranges valid
    /// (end > start when both present); speed in [0.5, 2.0]; per-segment output duration > 0 and the plan's
    /// total feasible vs the summed source material; transitions in {cut,fade,dissolve}; native_audio in
    /// P1-F (Option 8-i): parse the editorial candidates + event times for a Moment from its LOCAL
    /// MomentUnderstanding JSON, for the EvidenceFrameMapper. Reads visual_candidates / narrative_candidates
    /// (start/end/peak/confidence) + observed.events (start/end) — all ADVISORY, as persisted. Returns empty
    /// lists for an absent/older record (the mapper then uses its uniform-overview fallback). Never parses the
    /// untrusted model `evidence` string.
    static func editorialCandidates(for momentId: UUID, context: ModelContext)
        -> (visual: [EvidenceCandidate], narrative: [EvidenceCandidate], events: [EvidenceCandidate]) {
        guard let mu = (try? context.fetch(FetchDescriptor<MomentUnderstandingModel>(
            predicate: #Predicate { $0.momentId == momentId })))?.first,
            let data = mu.understandingJSON.data(using: .utf8),
            let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return ([], [], []) }

        func cands(_ arr: Any?) -> [EvidenceCandidate] {
            guard let list = arr as? [[String: Any]] else { return [] }
            return list.compactMap { c in
                guard let s = (c["start_time"] as? NSNumber)?.doubleValue,
                      let e = (c["end_time"] as? NSNumber)?.doubleValue else { return nil }
                return EvidenceCandidate(start: s, end: e,
                                         peak: (c["peak_time"] as? NSNumber)?.doubleValue,
                                         confidence: (c["confidence"] as? NSNumber)?.doubleValue)
            }
        }
        var visual: [EvidenceCandidate] = []
        var narrative: [EvidenceCandidate] = []
        if let ed = root["editorial"] as? [String: Any] {
            visual = cands(ed["visual_candidates"]); narrative = cands(ed["narrative_candidates"])
        }
        var events: [EvidenceCandidate] = []
        if let observed = root["observed"] as? [String: Any],
           let evs = observed["events"] as? [[String: Any]] {
            for ev in evs {
                guard let s = (ev["start_time"] as? NSNumber)?.doubleValue else { continue }
                let e = (ev["end_time"] as? NSNumber)?.doubleValue ?? s     // end_time optional -> point event
                events.append(EvidenceCandidate(start: s, end: e, peak: nil, confidence: nil))
            }
        }
        return (visual, narrative, events)
    }

    /// P0 — assemble the reconciling MomentEvidenceAccounting census (stages 1-10) from the pieces each stage
    /// produced. Pure + static (unit-testable): the eligibility census from build(), the set of Moment ids that
    /// actually got a sheet, the per-Moment sheet-miss reasons from the visual budget, and the R6-unrestorable
    /// id set. For an eligible Moment with no sheet and no recorded reason, the reason is inferred ONLY from
    /// directly-known facts (not-requested for text-only; evicted/unrestorable from the restore set) — never
    /// guessed from the final plan. The returned census's `reconciles` MUST be true for a well-formed run.
    static func assembleEvidenceAccounting(
        build: EditPlanRequestBuilder.Build,
        wantMultimodal: Bool,
        sheetedIds: Set<String>,
        sheetMissReasons: [String: SheetMissReason],
        restoreUnavailableIds: Set<String>
    ) -> MomentEvidenceAccounting {
        let e = build.eligibility
        var a = MomentEvidenceAccounting()
        a.linkedCount = e.linkedCount
        a.completedAUCount = e.completedAUCount
        a.missingAUCount = e.ineligibleNoAU.count
        a.positiveDurationCount = e.positiveDurationCount
        a.renderableCount = e.renderableCount
        a.eligibleCount = e.eligibleIds.count
        a.ineligibleNoAU = e.ineligibleNoAU.count
        a.ineligibleNoDuration = e.ineligibleNoDuration.count
        a.ineligibleNotRenderable = e.ineligibleNotRenderable.count
        a.ineligibleIds = (e.ineligibleNoAU + e.ineligibleNoDuration + e.ineligibleNotRenderable)
            .map { $0.uuidString.lowercased() }
        a.visualRequested = wantMultimodal

        var missing: [String] = []
        var byReason: [String: Int] = [:]
        for mid in e.eligibleIds {
            let key = mid.uuidString.lowercased()
            if sheetedIds.contains(key) { continue }   // got a sheet -> not a miss
            // Resolve the miss reason from directly-known facts, most specific first.
            let reason: SheetMissReason
            if !wantMultimodal {
                reason = .notRequested
            } else if let r = sheetMissReasons[key] {
                reason = r
            } else if restoreUnavailableIds.contains(key) {
                reason = .unrestorable
            } else {
                // Eligible, visual requested, no sheet, no recorded extraction failure, not reported
                // unrestorable -> it was evicted and the restore did not make it local in time.
                reason = .evictedNotRestored
            }
            missing.append(key)
            byReason[reason.rawValue, default: 0] += 1
        }
        a.sheetedCount = a.eligibleCount - missing.count
        a.missingSheetCount = missing.count
        a.sheetMissByReason = byReason
        a.eligibleWithoutSheetIds = missing
        return a
    }

    /// {keep,duck,mute}.
    static func validate(plan: EditPlanV2,
                         resolver: (String) -> URL?,
                         includedMedia: [MomentMedia]) -> String? {
        guard plan.feasible else { return "planner marked the plan infeasible" }
        guard !plan.segments.isEmpty else { return "plan has no segments" }

        // Map Moment id (lowercased) -> source duration, for the duration-feasibility check.
        let durationById = Dictionary(uniqueKeysWithValues:
            includedMedia.map { ($0.momentId.uuidString.lowercased(), $0.durationSeconds) })

        var sourceSum = 0.0
        var outputSum = 0.0
        for seg in plan.segments.sorted(by: { $0.order < $1.order }) {
            // referenced Moment resolves to a local file
            guard resolver(seg.assetId) != nil else {
                return "segment \(seg.order) references Moment \(seg.assetId) with no local file"
            }
            // source range validity
            if let a = seg.sourceStartSeconds, let b = seg.sourceEndSeconds, b <= a {
                return "segment \(seg.order) has an invalid source range (end <= start)"
            }
            if let a = seg.sourceStartSeconds, a < 0 {
                return "segment \(seg.order) has a negative source start"
            }
            // speed in [0.5, 2.0] (V1 renderer limit)
            if let s = seg.speed, s < 0.5 || s > 2.0 {
                return "segment \(seg.order) speed \(s) out of range [0.5, 2.0]"
            }
            // per-segment output duration must be positive
            guard seg.outputDurationSeconds > 0 else {
                return "segment \(seg.order) has non-positive output duration"
            }
            // transition type
            if let t = seg.transition?.type, !["cut", "fade", "dissolve"].contains(t) {
                return "segment \(seg.order) has unsupported transition '\(t)'"
            }
            // native audio
            guard ["keep", "duck", "mute"].contains(seg.nativeAudio) else {
                return "segment \(seg.order) has unsupported native_audio '\(seg.nativeAudio)'"
            }
            // source material available for the requested span (speed-adjusted). An output segment of
            // duration d at speed s consumes d*s seconds of source; it cannot exceed the clip length.
            let srcDur = durationById[seg.assetId.lowercased()]
            if let avail = srcDur, avail > 0 {
                let consumed = seg.outputDurationSeconds * (seg.speed ?? 1.0)
                if consumed > avail + 0.05 {
                    return "segment \(seg.order) needs \(String(format: "%.2f", consumed))s of source but the clip is only \(String(format: "%.2f", avail))s"
                }
            }
            sourceSum += (srcDur ?? seg.outputDurationSeconds)
            outputSum += seg.outputDurationSeconds
        }

        // whole-plan duration feasibility: total output cannot exceed the summed source material
        if outputSum > sourceSum + 0.1 {
            return "total output \(String(format: "%.2f", outputSum))s exceeds available source \(String(format: "%.2f", sourceSum))s"
        }
        return nil
    }

    // MARK: - Persistence

    private func persist(result: RenderResult,
                         plan: EditPlanV2,
                         story: StoryModel,
                         build: EditPlanRequestBuilder.Build) -> GeneratedOutputModel {
        let momentIds = build.includedMedia.map(\.momentId)
        let fingerprint = Self.fingerprint(for: momentIds, story: story)
        let provenance = Self.provenance(plan: plan)

        // M-e: persist the EXACT executable plan so a soundtrack-only re-render (Change Music) can reuse the
        // visual edit verbatim without re-invoking the Edit Planner. This is the post-refinement plan — the one
        // the renderer actually consumed. Encoded with the canonical snake_case encoder (EditPlan/2 wire shape).
        let planJSON: String? = (try? StoryContractCoding.encoder().encode(plan)).flatMap { String(data: $0, encoding: .utf8) }
        let musicRef: String = {
            guard let tid = pendingMusic?.trackId else { return "none" }
            // Imported My Music carries a "mymusic:<uuid>" trackId already; a provider track is a bare id.
            return tid.hasPrefix("mymusic:") ? tid : "provider:\(tid)"
        }()

        let output = GeneratedOutputModel(
            title: story.title,
            durationSeconds: result.durationSeconds,
            momentIds: momentIds,                       // back-compat mirror
            relativeFilePath: result.relativePath,
            sourceMomentIds: momentIds,
            sourceFingerprint: fingerprint,
            editPlanProvenance: provenance,
            outputFormat: plan.outputFormat,
            renderWidth: Double(result.renderSize.width),
            renderHeight: Double(result.renderSize.height),
            isStale: false,
            soundtrackTitle: pendingMusic?.trackTitle,
            versionId: nil,                             // new render: versionId defaults to the row id
            parentVersionId: pendingParentVersionId,    // Explore: the user-selected parent; nil for original
            operationType: pendingOperationType,        // "another_version" for Explore; else "original"
            editPlanJSON: planJSON,
            soundtrackRole: pendingMusic?.soundtrackRole,
            nativeAudioPriority: pendingMusic?.nativeAudioPriority,
            soundPreferenceRaw: story.effectiveSoundPreference.rawValue,
            musicAssetRef: musicRef,
            // P1-A provenance (owner §2): editorialTypeRaw records the AUTHORITATIVE type of an EXPLICIT P1
            // generation attempt — NOT an inferred Story preference. While STORY_EDITORIAL_TYPE_V2 is OFF there
            // is no genuine P1 editorial selection and the run is plain v5.2 behavior, so we stamp NOTHING
            // (nil = legacy/unspecified) rather than mislabel a v5.2 output with a guessed type. When the flag
            // is ON, the type is resolved from the Story's selection (a custom/unreconstructable seed still
            // yields nil — never guessed as Full Story). Pure provenance either way; never changes planning.
            // P1-A/P1-C provenance: editorialTypeRaw records the AUTHORITATIVE type the ATTEMPT resolved at its
            // boundary (Original=explicit|Highlights-default, Revise=inherit base, Explore=switch|inherit) and
            // OWNED for the whole async lifecycle — never re-derived here from mutable Story state. nil when the
            // flag is OFF (plain v5.2) or a legacy base had no stamped type (never guessed as Full Story).
            editorialTypeRaw: pendingEditorialType)
        output.story = story
        context.insert(output)
        story.generatedOutputs.append(output)
        story.updatedAt = .now
        // INVARIANT (02 §): Create != Complete — status is deliberately unchanged.
        // Prior successful outputs are LEFT in place; we only ever ADD a new one once the render succeeds.
        try? context.save()
        // R7-D: enqueue the rendered MP4 for VERIFIED cloud backup (auto-enroll is a no-op unless the active
        // account has Auto Backup ON). Fire-and-forget off the render path; the queue reuses the R4 multipart
        // pipeline and NEVER deletes the local MP4. Stamps cloudMediaId + cloudVerifiedAt once verified.
        GeneratedOutputBackupQueue.sharedAutoEnroll(output)
        return output
    }

    /// SHORT provenance: schema_version + planner model/none + planned duration (NOT raw plan JSON).
    static func provenance(plan: EditPlanV2) -> String {
        let model = plan.musicAssetId == nil ? "none" : "music"
        return "\(plan.schemaVersion); model=\(model); planned=\(String(format: "%.2f", plan.targetDurationSeconds))s"
    }

    // MARK: - Lifecycle terminal helpers

    private func finishFailed(_ error: StoryCreationError) {
        if let rel = partialRelativePath { cleanup(relative: rel) }
        planningSubstatus = nil
        lastFailure = error
        state = .failed(message: error.errorDescription ?? L10n.t("Creation failed."))
        dropPreparingAttempt()
    }

    private func finishCancelled() {
        if let rel = partialRelativePath { cleanup(relative: rel) }
        planningSubstatus = nil
        state = .cancelled
        dropPreparingAttempt()
    }

    /// An attempt that ENDED (failed / cancelled) before anything reached the server leaves nothing to resume:
    /// delete its "preparing" row so a later foreground never re-runs a failure (e.g. insufficient material)
    /// in a loop. Rows past submit are untouched (submitting keeps its bytes for lost-reply recovery; failures
    /// after submit are handled by markPendingFailed).
    private func dropPreparingAttempt() {
        guard let sid = lastStory?.id, let row = fetchPending(storyId: sid), row.isRecoverable,
              row.phase == "preparing", row.jobId == nil,
              !PendingJobSubmitStore.exists(operationId: row.operationId) else { return }
        context.delete(row)
        try? context.save()
    }

    private func cleanup(relative: String) {
        let url = RenderOutputStore.shared.absoluteURL(for: relative)
        try? FileManager.default.removeItem(at: url)
        partialRelativePath = nil
    }

    // MARK: - Staleness fingerprint (pure, static, testable)
    //
    // MVP FINGERPRINT SEMANTICS
    // -------------------------
    // The fingerprint is a stable hash of, for each INCLUDED Moment (sorted by id
    // so order is irrelevant):
    //     <moment id> | <asset.relativePath> | <asset.durationSeconds>
    //
    // Consequences, by design:
    //   * Adding or removing a Moment changes the set -> fingerprint changes -> stale.
    //   * SOURCE-MEDIA REPLACEMENT UNDER AN UNCHANGED MOMENT ID INVALIDATES THE
    //     OUTPUT: swapping the file (new relativePath) or re-trimming it to a new
    //     duration changes the per-Moment line even though the Moment id is the same.
    //   * We deliberately DO NOT fold StoryGuide dimension ids into the fingerprint
    //     (a Guide re-dimensioning that leaves the actual media untouched does not,
    //     for MVP, invalidate an already-rendered video).
    //   * A Moment with no asset contributes a stable "<id>|-|0" line (so a Moment
    //     losing its media still changes the fingerprint).
    //
    // The hash is a dependency-free stable digest. Swift's Hasher is NOT stable
    // across launches, so we hash the canonical string with a deterministic FNV-1a
    // — reproducible across processes, which staleness detection requires.

    /// Compute the fingerprint for an explicit set of Moment ids against a Story's
    /// current Moments. Only ids present on the Story contribute (an id not found
    /// contributes a "<id>|-|0" line, so a vanished Moment still shifts the hash).
    static func fingerprint(for momentIds: [UUID], story: StoryModel) -> String {
        let byId = Dictionary(uniqueKeysWithValues: story.moments.map { ($0.id, $0) })
        let lines = momentIds
            .sorted { $0.uuidString < $1.uuidString }
            .map { id -> String in
                if let m = byId[id] {
                    let rel = m.asset?.relativePath ?? "-"
                    let dur = m.asset?.durationSeconds ?? 0
                    return "\(id.uuidString)|\(rel)|\(dur)"
                }
                return "\(id.uuidString)|-|0"
            }
        return fnv1aHex(lines.joined(separator: "\n"))
    }

    /// Is a stored output stale vs the Story's CURRENT included Moments? Recomputes
    /// the fingerprint from the output's own `sourceMomentIds` against the live
    /// Story and compares to the stored `sourceFingerprint`.
    static func isOutputStale(output: GeneratedOutputModel, story: StoryModel) -> Bool {
        let ids = output.sourceMomentIds.isEmpty ? output.momentIds : output.sourceMomentIds
        let current = fingerprint(for: ids, story: story)
        return current != output.sourceFingerprint
    }

    /// Deterministic, cross-process-stable 64-bit FNV-1a digest, hex-encoded.
    static func fnv1aHex(_ s: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        let prime: UInt64 = 0x100000001b3
        for byte in s.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* prime
        }
        return String(hash, radix: 16)
    }
}

// MARK: - Durable pending-operation persistence + recovery (P0 Phases 1-3)
//
// These methods keep ONE PendingOperationModel row per Story in sync with the pipeline, and drive recovery of
// an operation whose app was backgrounded, suspended, or force-quit. Recovery NEVER submits a second model
// request: it reuses the persisted jobId/operationId and only polls/fetches/renders. Single-flight is enforced
// by `isCreating` and a per-Story non-terminal-row guard, so repeated foreground/reopen events cannot create
// duplicate polling or rendering tasks.
extension StoryCreationCoordinator {

    /// Fetch the (at most one) non-terminal pending operation for a Story.
    private func fetchPending(storyId: UUID) -> PendingOperationModel? {
        let desc = FetchDescriptor<PendingOperationModel>(
            predicate: #Predicate { $0.storyId == storyId })
        let rows = (try? context.fetch(desc)) ?? []
        return rows.first { $0.isRecoverable } ?? rows.first
    }

    /// Read-only: does this Story have an operation that can be RESUMED (not yet saved/abandoned)? The UI uses
    /// this to offer "resume" instead of silently re-creating, and to decide whether reopen should recover.
    func hasRecoverablePendingOperation(storyId: UUID) -> Bool {
        guard let row = fetchPending(storyId: storyId) else { return false }
        return Self.isResumable(row)
    }

    /// How long an attempt killed DURING PREPARATION stays resumable. Resuming it submits paid AI, so it must
    /// never start by surprise hours later; past this window the row is discarded and the user simply creates
    /// again.
    static let preparingResumeWindow: TimeInterval = 30 * 60

    /// Single source of truth for "can this row be resumed?" (coordinator, app-level recovery, Result banner):
    /// a submitted job, a lost reply whose exact bytes are cached, or a recent pre-submit "preparing" attempt.
    static func isResumable(_ row: PendingOperationModel, now: Date = .now) -> Bool {
        guard row.isRecoverable else { return false }
        if row.jobId != nil || PendingJobSubmitStore.exists(operationId: row.operationId) { return true }
        return isPreparing(row) && now.timeIntervalSince(row.updatedAt) < preparingResumeWindow
    }

    /// True when the Story still points at a planning job that has ENDED (failed / cancelled / expired, or its
    /// pending row was abandoned), so reusing it could only replay that terminal state. A handle whose job may
    /// still be live is NOT stale: no observed terminal status and no abandoned row.
    static func hasStaleTerminalJob(_ story: StoryModel, pending: PendingOperationModel?) -> Bool {
        guard story.planJobId != nil || story.planOperationId != nil else { return false }
        if let s = story.planJobStatus, ["failed", "cancelled", "expired"].contains(s) { return true }
        if let row = pending, row.operationId == story.planOperationId, !row.isRecoverable { return true }
        return false
    }

    /// Drop a terminal job's handles so the next attempt mints a fresh operation id and submits a new job.
    /// Keeps planJobStatus as the advisory "last outcome". The caller saves the context.
    static func clearTerminalJobHandles(_ story: StoryModel) {
        story.planJobId = nil
        story.planOperationId = nil
    }

    /// Pre-submit attempt: recorded at create start, nothing sent yet.
    static func isPreparing(_ row: PendingOperationModel) -> Bool {
        row.isRecoverable && row.phase == "preparing" && row.jobId == nil
            && !PendingJobSubmitStore.exists(operationId: row.operationId)
    }

    /// Decode a JSON blob persisted on a pending row (revision context / music plan); nil when absent/invalid.
    static func decodeStoredJSON(_ s: String?) -> JSONValue? {
        guard let s, let d = s.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(JSONValue.self, from: d)
    }

    private static func encodeStoredJSON(_ v: JSONValue?) -> String? {
        guard let v, let d = try? JSONEncoder().encode(v) else { return nil }
        return String(data: d, encoding: .utf8)
    }

    /// The user stopped a background (recovered) attempt from the Story screen. Tells the server to cancel the
    /// job if one exists (no further model time), drops the recoverable rows so no foreground pass resumes it
    /// again, and clears the Story's in-flight handles so the next create mints a fresh operation instead of
    /// reusing this job. Existing versions are untouched.
    func cancelPendingOperation(story: StoryModel) {
        // #Predicate can only capture plain values, not a key path on another model: copy the id first.
        let storyId = story.id
        let desc = FetchDescriptor<PendingOperationModel>(predicate: #Predicate { $0.storyId == storyId })
        let jobIds = ((try? context.fetch(desc)) ?? []).filter(\.isRecoverable).compactMap(\.jobId)
        for jid in Set(jobIds + [story.planJobId].compactMap { $0 }) {
            Task { await jobClient.cancel(jobId: jid) }
        }
        abandonPendingOperations(storyId: story.id)
        story.planOperationId = nil; story.planJobId = nil; story.planJobStatus = nil
        try? context.save()
        MediaEngineV1.beacon("editplan-recover: user cancelled background attempt story=\(story.id.uuidString.prefix(8))")
    }

    /// Mark every recoverable pending op for a Story as abandoned (user deliberately started a new operation).
    /// Keeps the rows briefly as abandoned tombstones then they are pruned on next fetch upsert; simplest is to
    /// delete them outright since the new operation supersedes.
    func abandonPendingOperations(storyId: UUID) {
        let desc = FetchDescriptor<PendingOperationModel>(predicate: #Predicate { $0.storyId == storyId })
        for row in ((try? context.fetch(desc)) ?? []) where row.isRecoverable {
            PendingJobSubmitStore.remove(operationId: row.operationId)
            context.delete(row)
        }
        try? context.save()
    }

    /// Create-or-update the durable row for the CURRENT in-memory operation context. Called at each pipeline
    /// transition. Captures everything a fresh coordinator needs to resume without re-inference.
    func upsertPending(story: StoryModel, operationId: String, jobId: String?, phase: String,
                       jobStatus: String? = nil, planJSON: String? = nil, fingerprint: String? = nil) {
        let row: PendingOperationModel
        if let existing = fetchPending(storyId: story.id), existing.operationId == operationId {
            row = existing
        } else {
            row = PendingOperationModel(storyId: story.id, operationId: operationId,
                                        operationType: pendingOperationType,
                                        editorialTypeRaw: pendingEditorialType)
            context.insert(row)
        }
        row.jobId = jobId ?? row.jobId
        row.operationType = pendingOperationType
        row.editorialTypeRaw = pendingEditorialType
        row.baseVersionId = pendingParentVersionId?.uuidString ?? row.baseVersionId
        row.requestFingerprint = fingerprint ?? row.requestFingerprint
        row.phase = phase
        if let jobStatus { row.jobStatus = jobStatus }
        if let planJSON { row.planJSON = planJSON }
        row.musicSelectionRef = Self.musicRef(for: pendingMusic) ?? row.musicSelectionRef
        row.soundtrackRole = pendingMusic?.soundtrackRole ?? row.soundtrackRole
        row.nativeAudioPriority = pendingMusic?.nativeAudioPriority ?? row.nativeAudioPriority
        row.outputFormat = lastOutputFormat
        row.targetSeconds = lastTargetSeconds
        // Resume-from-preparing inputs (only overwritten when known, so a resumed run never erases them).
        if let rc = Self.encodeStoredJSON(pendingRevisionContext) { row.revisionContextJSON = rc }
        row.directedByCustomize = pendingDirectedByCustomize
        if let plan = pendingMusic?.musicPlanJSON, case .object(let o) = plan, !o.isEmpty,
           let s = Self.encodeStoredJSON(plan) {
            row.musicPlanJSON = s
        }
        row.updatedAt = .now
        try? context.save()
    }

    private func updatePendingStatus(story: StoryModel, jobStatus: String) {
        guard let row = fetchPending(storyId: story.id), row.isRecoverable else { return }
        row.jobStatus = jobStatus
        if jobStatus == "running" && row.phase == "submitted" { row.phase = "planning" }
        row.updatedAt = .now
        try? context.save()
    }

    private func markPendingRendering(story: StoryModel) {
        guard let row = fetchPending(storyId: story.id), row.isRecoverable else { return }
        row.phase = "rendering"; row.updatedAt = .now
        try? context.save()
    }

    /// failure_category values for an operation the server REFUSED (never planned). The Story screen keys its copy off them.
    static let refusedCategoryBilling = "billing_denied"
    static let refusedCategoryQuota = "quota_denied"

    /// The server definitively refused this operation (402 entitlement / 429 usage cap): a lost-reply resend can only
    /// replay the refusal. Mark the pending row terminal (drops the cached submit bytes) and clear the job handles so
    /// nothing resumes it and the next Create / Another Version mints a NEW operation. Retryable refusals (busy, 503)
    /// do NOT come here: they keep the cached bytes for recovery.
    func endRefusedOperation(story: StoryModel, category: String) {
        markPendingFailed(story: story, category: category)
        Self.clearTerminalJobHandles(story)
        story.planJobStatus = "failed"
        try? context.save()
    }

    private func markPendingFailed(story: StoryModel, category: String?) {
        guard let row = fetchPending(storyId: story.id) else { return }
        PendingJobSubmitStore.remove(operationId: row.operationId)
        row.failureCategory = category; row.jobStatus = "failed"
        // Mark the op TERMINAL (abandoned) so the app-level recovery does NOT re-resume this failed job on
        // every foreground (that caused an infinite resume->failed loop, and once planJobId was cleared it
        // re-submitted a fresh explore job, losing the directive). The user retries via Create another version,
        // which mints a NEW operation. A backend enqueue_lost / provider failure is surfaced once, not looped.
        row.phase = "abandoned"
        row.updatedAt = .now
        try? context.save()
    }

    /// Exactly-once finalize: the output was persisted, so the operation is logically SAVED. Delete every
    /// pending row for this Story so no later foreground/reopen can re-render this plan into a duplicate version.
    private func finalizePending(story: StoryModel) {
        let sid = story.id
        let desc = FetchDescriptor<PendingOperationModel>(predicate: #Predicate { $0.storyId == sid })
        for row in ((try? context.fetch(desc)) ?? []) {
            PendingJobSubmitStore.remove(operationId: row.operationId)
            context.delete(row)
        }
        try? context.save()
    }

    /// Stable string handle for a resolved music selection (so a resumed render can re-resolve the same track).
    static func musicRef(for music: MusicSelection?) -> String? {
        guard let tid = music?.trackId else { return nil }
        return tid.hasPrefix("mymusic:") ? tid : "provider:\(tid)"
    }

    /// RESUME an unfinished operation for a Story after foreground/reopen/relaunch. Reuses the persisted
    /// operationId + jobId — NEVER a new submit. `music` is an optionally pre-resolved selection (the view
    /// re-resolves the persisted track where feasible); when nil the resume renders no-music rather than block.
    ///
    /// - queued/running  -> resume polling the existing job, then validate + render + persist.
    /// - completed/plan_ready -> fetch/use the saved plan, render + persist (no re-poll if planJSON saved).
    /// - failed          -> surface the failure (no new inference).
    /// - expired         -> surface + offer a fresh attempt.
    ///
    /// Single-flight: refuses if a creation is already in flight for this coordinator (duplicate-task guard).
    @discardableResult
    func resumePendingOperation(for story: StoryModel, music: MusicSelection? = nil) -> Bool {
        guard !isCreating else { return false }                 // a run already owns this coordinator
        guard let row = fetchPending(storyId: story.id), row.isRecoverable else { return false }
        // KILLED DURING PREPARATION: nothing reached the server, so re-run the pipeline from the start with the
        // SAME operation id (the server's idempotency makes a duplicate impossible). Past the resume window the
        // attempt is discarded instead — resuming submits paid AI and must never start by surprise much later.
        let preparing = Self.isPreparing(row)
        if preparing && !Self.isResumable(row) {
            context.delete(row); try? context.save()
            return false
        }
        // A LOST-REPLY attempt has no job id yet but kept its exact submit bytes: re-send them (same operation
        // id + payload -> the server returns the SAME job, or creates it if the first POST never arrived), then
        // resume exactly like any other in-flight job. Never a new inference.
        let cachedSubmit = row.jobId == nil ? PendingJobSubmitStore.load(operationId: row.operationId) : nil
        guard row.jobId != nil || cachedSubmit != nil || preparing else { return false }
        guard Self.claimActive(story.id, by: self) else { return false }  // another coordinator already resuming/creating
        // Rehydrate the in-memory operation context from the durable row so persist() keeps lineage/music/type.
        lastStory = story
        lastOutputFormat = row.outputFormat ?? "vertical"
        lastTargetSeconds = row.targetSeconds
        pendingMusic = music
        lastMusic = music
        pendingOperationType = row.operationType
        pendingEditorialType = row.editorialTypeRaw   // P1-C: resume uses the PERSISTED attempt type, not a re-derivation
        pendingParentVersionId = row.baseVersionId.flatMap(UUID.init(uuidString:))
        // The EXACT context the attempt was built with when stored (required for a pre-submit Revise, whose
        // directives exist nowhere else); legacy rows fall back to the previous rebuild.
        pendingRevisionContext = Self.decodeStoredJSON(row.revisionContextJSON)
            ?? Self.rebuildRevisionContext(for: story, row: row)
        pendingDirectedByCustomize = row.directedByCustomize ?? false
        story.planOperationId = row.operationId
        story.planJobId = row.jobId
        isCreating = true
        cancelRequested = false
        Self.setKeepAwake(true, story.id)
        beginContinuedProcessing(story.id)
        MediaEngineV1.beacon("editplan-recover: resume op=\(row.operationType) phase=\(row.phase) "
            + "job=\(row.jobId?.prefix(8) ?? "lost-reply") music=\(music == nil ? "none" : "set")")
        task = Task { [weak self] in
            guard let self else { return }
            if let cachedSubmit {
                switch await self.recoverLostReply(cachedSubmit, story: story, row: row) {
                case .recovered:
                    break
                case .refused(let error):
                    // The server definitively refused the resend (402 / 429 cap): the row is already ended, so the
                    // Story screen's banner clears and the next attempt mints a new operation.
                    self.isCreating = false; self.task = nil
                    Self.setKeepAwake(false, story.id); Self.releaseActive(story.id, by: self)
                    self.finishFailed(error)
                    return
                case .unreachable:
                    // Could not reach the server (offline): leave the row + bytes for the next foreground/reopen.
                    self.isCreating = false; self.task = nil
                    Self.setKeepAwake(false, story.id); Self.releaseActive(story.id, by: self)
                    self.finishFailed(.planTransport("couldn't reach Story — reopen to continue"))
                    return
                }
            }
            await self.resumeRun(story: story, row: row)
        }
        return true
    }

    enum LostReplyOutcome { case recovered, unreachable, refused(StoryCreationError) }

    /// Re-send a lost-reply submit's exact bytes (bounded retries) and adopt the returned job id. A definitive server
    /// refusal (402 entitlement / 429 usage cap) ENDS the operation instead of being retried as "unreachable" forever.
    private func recoverLostReply(_ prepared: PreparedJobSubmit, story: StoryModel, row: PendingOperationModel) async -> LostReplyOutcome {
        for attempt in 0..<3 {
            do {
                let jid = try await jobClient.submitPrepared(prepared)
                story.planJobId = jid; story.planJobStatus = "queued"; try? context.save()
                row.jobId = jid; row.phase = "planning"; row.updatedAt = .now; try? context.save()
                PendingJobSubmitStore.remove(operationId: row.operationId)
                MediaEngineV1.beacon("editplan-recover: lost reply recovered job=\(jid.prefix(8)) attempt=\(attempt + 1)")
                return .recovered
            } catch let EditPlanJobError.entitlementDenied(denial) {
                MediaEngineV1.beacon("editplan-recover: resend refused 402 code=\(denial.code.rawValue)")
                endRefusedOperation(story: story, category: Self.refusedCategoryBilling)
                return .refused(.entitlementDenied(denial))
            } catch let EditPlanJobError.quotaExceeded(scope, _) {
                MediaEngineV1.beacon("editplan-recover: resend refused 429 cap")
                endRefusedOperation(story: story, category: Self.refusedCategoryQuota)
                return .refused(.quotaDenied(EditPlanJobError.quotaExceeded(scope: scope, retryAfter: nil).errorDescription
                                             ?? "You've reached a usage limit."))
            } catch {
                MediaEngineV1.beacon("editplan-recover: lost-reply resend failed attempt=\(attempt + 1) "
                    + "code=\((error as NSError).code)")
                try? await Task.sleep(nanoseconds: UInt64(800_000_000 * (attempt + 1)))
            }
        }
        return .unreachable
    }

    /// Drive a resumed operation to completion. For plan_ready with a saved plan we SKIP planning entirely and
    /// render from the saved plan; otherwise we re-enter the normal run (which reuses jobId -> no re-inference).
    private func resumeRun(story: StoryModel, row: PendingOperationModel) async {
        defer { isCreating = false; task = nil; Self.setKeepAwake(false, story.id); endContinuedProcessing(story.id); Self.releaseActive(story.id, by: self) }
        // Fast render-resume: a saved, completed plan -> render directly (Phase 3), no poll, no re-inference.
        if row.phase == "plan_ready" || row.phase == "rendering", let json = row.planJSON,
           let data = json.data(using: .utf8),
           let plan = try? StoryContractCoding.decoder().decode(EditPlanV2.self, from: data) {
            await renderResumedPlan(plan, story: story)
            return
        }
        // Otherwise re-enter the normal pipeline: it rebuilds the request, sees story.planJobId set, and
        // RESUMES POLLING the existing job (never re-submits). Completion -> validate -> render -> persist.
        await run(story: story, outputFormat: lastOutputFormat, targetSeconds: lastTargetSeconds)
    }

    /// Render a recovered plan through the same validate+render+persist tail as a fresh run, so lineage,
    /// soundtrack, parent version, operationType and exactly-once persistence are identical.
    private func renderResumedPlan(_ plan0: EditPlanV2, story: StoryModel) async {
        state = .preparing
        let build: EditPlanRequestBuilder.Build
        do {
            build = try EditPlanRequestBuilder.build(
                story: story, context: context, targetSeconds: lastTargetSeconds, outputFormat: lastOutputFormat,
                musicPlan: nil, musicAssetId: nil, musicAnalysis: nil,
                revisionContext: nil)
        }
        catch { return finishFailed(.planUnavailable) }

        let plan = plan0
        // PRE-RENDER RESTORE (same as the fresh path): a recovered plan may reference a cloud-only Moment the
        // cloud-aware planner selected. Restore the selected Moments' originals via R6 before resolving.
        let selectedAssetIds = Set(plan.segments.map { $0.assetId.lowercased() })
        let selectedMoments = story.moments.filter { selectedAssetIds.contains($0.id.uuidString.lowercased()) }
        let restoreResult = await MomentResolver.resolveEnsuringLocal(
            moments: selectedMoments, context: context,
            activeOwner: AuthStore.shared?.storyUserId,
            token: { await AuthStore.shared?.validAccessToken() },
            onProgress: { [weak self] done, total in
                // Honest sub-line while cloud-only originals download before rendering.
                self?.planningSubstatus = L10n.t("Downloading your clips (\(min(done + 1, total)) of \(total))…")
            })
        var renderMediaById = Dictionary(build.includedMedia.map { ($0.momentId, $0) }) { a, _ in a }
        for md in restoreResult.media { renderMediaById[md.momentId] = md }
        let renderMedia = Array(renderMediaById.values)

        planningSubstatus = nil
        state = .validating
        let resolver = MomentResolver.urlResolver(for: renderMedia)
        if let reason = Self.validate(plan: plan, resolver: resolver, includedMedia: renderMedia) {
            return finishFailed(.invalidPlan(reason))
        }
        state = .rendering(progress: 0)
        markPendingRendering(story: story)
        let effectiveSoundtrack = pendingMusic?.soundtrackURL ?? soundtrackURL
        let inputs = MediaEngineInputs(
            plan: plan, resolveMomentURL: resolver,
            soundtrackURL: effectiveSoundtrack,
            musicAnalysis: pendingMusic?.analysis ?? musicAnalysis,
            soundtrackRole: pendingMusic?.soundtrackRole ?? "supportive",
            nativeAudioPriority: pendingMusic?.nativeAudioPriority ?? "selective")
        let result: RenderResult
        do {
            result = try await renderer.render(inputs,
                progress: { [weak self] p in
                    Task { @MainActor in
                        guard let self else { return }
                        if case .rendering = self.state { self.state = .rendering(progress: Double(p)) }
                    } },
                shouldCancel: { [weak self] in self?.cancelRequested ?? false })
        } catch {
            if cancelRequested { return finishCancelled() }
            return finishFailed(.renderFailed(String(describing: error)))
        }
        if cancelRequested { cleanup(relative: result.relativePath); return finishCancelled() }

        if pendingOperationType == "another_version", let parentId = pendingParentVersionId,
           let parent = story.generatedOutputs.first(where: { ($0.versionId ?? $0.id) == parentId }) {
            lastDiversity = RevisionContextBuilder.diversity(parent: parent, newPlan: plan)
        }
        let output = persist(result: result, plan: plan, story: story, build: build)
        story.planOperationId = nil; story.planJobId = nil; story.planJobStatus = "completed"
        finalizePending(story: story)
        try? context.save()
        state = .completed(output)
    }

    /// Reconstruct the per-run revision context for a resumed Explore/revision operation from the live Story +
    /// durable row. Explore rebuilds from the recorded parent; original/revision carry no reconstructable soft
    /// base here (revision's exact base-plan directives are not reconstructable post-relaunch -> resume renders
    /// the ALREADY-PLANNED result, which is what recovery needs, not a re-plan).
    private static func rebuildRevisionContext(for story: StoryModel, row: PendingOperationModel) -> JSONValue? {
        guard row.operationType == "another_version", let pid = row.baseVersionId.flatMap(UUID.init(uuidString:)),
              let parent = story.generatedOutputs.first(where: { ($0.versionId ?? $0.id) == pid }) else { return nil }
        let recents = story.generatedOutputs.sorted { $0.createdAt > $1.createdAt }
        return RevisionContextBuilder.explore(parent: parent, recents: recents)
    }
}
