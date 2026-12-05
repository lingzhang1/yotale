import AVFoundation
import SwiftData
import XCTest
@testable import Story

// StoryCreationCoordinator tests (R-c Batch A §d). DETERMINISTIC: no network, no real render.
//
// The planner and the renderer are injected FAKES — the real EditPlannerService (network) and
// MediaEngineV1 (AVAssetExportSession, device/Xcode-gated) never run here. We assert the exact state
// sequence, the typed failure handling (503/422 -> failed, never a fabricated plan), that the renderer
// is NEVER reached on an invalid plan, the duplicate-job guard, cancellation, the staleness fingerprint
// semantics, and the music-ready seam threading. Style follows MediaEngineV1Tests / EditPlannerCaseGTests.
@MainActor
final class StoryCreationCoordinatorTests: XCTestCase {

    private var container: ModelContainer!
    private var ctx: ModelContext { container.mainContext }

    override func setUp() async throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try ModelContainer(
            for: StoryModel.self, MomentModel.self, AssetModel.self,
                 GeneratedOutputModel.self, LocalIdentityModel.self,
                 MomentUnderstandingModel.self, AssetUnderstandingJobModel.self,
                 StoryCoverageModel.self, StoryGuideModel.self, StoryMusicDirectionModel.self,
                 PendingOperationModel.self,
            configurations: config)
    }

    // MARK: - Fakes

    /// A planner that returns a canned plan or throws a canned EditPlannerServiceError.
    private struct FakePlanner: EditPlanning {
        enum Behavior { case ok(EditPlanV2), fail(EditPlannerServiceError) }
        let behavior: Behavior
        func plan(_ request: EditPlanRequestDTO) async throws -> EditPlanV2 {
            switch behavior {
            case .ok(let p): return p
            case .fail(let e): throw e
            }
        }
    }

    /// A job client that resolves the ASYNC create path synchronously in tests (the coordinator plans via the
    /// job client now, not the sync planner). Mirrors FakePlanner.Behavior into a terminal EditPlanJobState so
    /// the coordinator reaches .completed/.failed without any network. `.transport` throws so the poll surfaces
    /// a transport error (used by the 503/retry test).
    private final class FakeJobClient: EditPlanJobClienting {
        enum Behavior { case ok(EditPlanV2), failInfeasible(String), failUnavailable, throwTransport, staleThenOk(EditPlanV2),
                        refuse402, refuse429, adoptRefusedJob }
        var behavior: Behavior
        private(set) var submitCount = 0
        private(set) var pollCount = 0
        private(set) var polledJobIds: [String] = []
        private(set) var lastRequest: EditPlanRequestDTO?
        private(set) var lastSheets: [MomentContactSheet] = []
        private(set) var lastEvidenceAccounting: [String: Any]?
        private(set) var lastBuildProvenance: [String: Any]?
        private(set) var lastOperationId: String?
        /// Runs inside submit, BEFORE it returns — lets a test observe what was durably recorded pre-submit.
        var onSubmit: (() -> Void)?
        init(_ b: Behavior) { behavior = b }

        func submit(_ request: EditPlanRequestDTO, operationId: String, owner: String,
                    approach: EditingApproach, sheets: [MomentContactSheet], creativeBrief: String?,
                    critiqueRevision: Bool, evidenceAccounting: [String: Any]?,
                    buildProvenance: [String: Any]?) async throws -> String {
            onSubmit?()
            submitCount += 1
            lastOperationId = operationId
            lastRequest = request
            lastSheets = sheets
            lastEvidenceAccounting = evidenceAccounting
            lastBuildProvenance = buildProvenance
            try throwRefusalIfAny()
            return "fake-job-\(operationId)-\(submitCount)"
        }

        /// Billing V2: the server's definitive refusal at submit (402 entitlement / 429 usage cap).
        private func throwRefusalIfAny() throws {
            switch behavior {
            case .refuse402:
                throw EditPlanJobError.entitlementDenied(BillingDenial(code: .videoCreditsExhausted, action: "subscribe",
                                                                       videosRemaining: 0, momentsRemaining: 30))
            case .refuse429:
                throw EditPlanJobError.quotaExceeded(scope: "daily", retryAfter: nil)
            default: return
            }
        }

        /// The REAL client caches the exact submit bytes (lost-reply recovery) before posting. Model that for the
        /// refusal behaviors, which is where the stuck "submitting" row came from (dev 2026-11-21).
        func prepareSubmit(_ request: EditPlanRequestDTO, operationId: String, owner: String,
                           approach: EditingApproach, sheets: [MomentContactSheet], creativeBrief: String?,
                           critiqueRevision: Bool, evidenceAccounting: [String: Any]?,
                           buildProvenance: [String: Any]?) -> PreparedJobSubmit? {
            switch behavior {
            case .refuse402, .refuse429: return PreparedJobSubmit(body: Data("multipart".utf8), boundary: "b")
            default: return nil
            }
        }

        func pollUntilTerminal(jobId: String, maxSeconds: Int,
                               shouldCancel: @MainActor () -> Bool,
                               onState: @MainActor (EditPlanJobState) -> Void) async throws -> EditPlanJobState {
            if await shouldCancel() { throw CancellationError() }
            pollCount += 1
            polledJobIds.append(jobId)
            switch behavior {
            case .ok(let p):
                return EditPlanJobState(jobId: jobId, status: .completed, plan: p,
                                        failure: nil, failureDetail: nil, diagnostics: nil)
            case .failInfeasible(let r):
                return EditPlanJobState(jobId: jobId, status: .failed, plan: nil,
                                        failure: .materialInfeasible, failureDetail: r, diagnostics: nil)
            case .failUnavailable:
                return EditPlanJobState(jobId: jobId, status: .failed, plan: nil,
                                        failure: .providerError, failureDetail: "unavailable", diagnostics: nil)
            case .throwTransport:
                throw EditPlanJobError.transport(URLError(.timedOut))
            case .refuse402, .refuse429:
                return EditPlanJobState(jobId: jobId, status: .failed, plan: nil,
                                        failure: .providerError, failureDetail: "unexpected poll", diagnostics: nil)
            case .adoptRefusedJob:
                // A resend of a refused operation returns the SAME, already-failed job (server idempotency).
                return EditPlanJobState(jobId: jobId, status: .failed, plan: nil,
                                        failure: .billingDenied, failureDetail: "entitlement does not permit this video",
                                        diagnostics: nil)
            case .staleThenOk(let p):
                // First poll (the REUSED stale job) 404s; after the coordinator resubmits, the next poll ok's.
                if pollCount == 1 { throw EditPlanJobError.badStatus(404) }
                return EditPlanJobState(jobId: jobId, status: .completed, plan: p,
                                        failure: nil, failureDetail: nil, diagnostics: nil)
            }
        }

        func cancel(jobId: String) async { /* no-op in tests */ }

        // Lost-reply recovery seam: re-sending cached submit bytes returns the SAME job (server idempotency).
        private(set) var submitPreparedCount = 0
        func submitPrepared(_ prepared: PreparedJobSubmit) async throws -> String {
            submitPreparedCount += 1
            try throwRefusalIfAny()
            return "job-recovered"
        }
    }

    /// A renderer that records whether it was called + the inputs it saw, and returns a canned result
    /// (or throws, or blocks until cancel). NEVER touches AVFoundation. Reference type so flags survive.
    private final class FakeRenderer: StoryRendering, @unchecked Sendable {
        enum Behavior { case ok(RenderResult), fail(MediaEngineError), blockUntilCancel }
        let behavior: Behavior
        private(set) var called = false
        private(set) var seenSoundtrackURL: URL?
        private(set) var seenMusicAnalysis: MusicAnalysisV1?
        private(set) var seenPlan: EditPlanV2?
        init(_ b: Behavior) { behavior = b }
        func render(_ inputs: MediaEngineInputs,
                    progress: ((Float) -> Void)?,
                    shouldCancel: (() -> Bool)?) async throws -> RenderResult {
            called = true
            seenSoundtrackURL = inputs.soundtrackURL
            seenMusicAnalysis = inputs.musicAnalysis
            seenPlan = inputs.plan
            switch behavior {
            case .ok(let r): progress?(1.0); return r
            case .fail(let e): throw e
            case .blockUntilCancel:
                while shouldCancel?() == false {
                    try await Task.sleep(nanoseconds: 2_000_000)
                    if Task.isCancelled { break }
                }
                throw MediaEngineError.exportFailed("cancelled")
            }
        }
    }

    // MARK: - Builders

    private func newStory(target: Double? = 9.0) -> StoryModel {
        let s = StoryModel(title: "Learning Guitar", intentRawText: "my guitar journey",
                           intentTheme: "growth", intentTone: "warm", intentSummary: "learning to play")
        s.intentTargetDurationSeconds = target
        ctx.insert(s)
        return s
    }

    @discardableResult
    private func momentWithFile(_ story: StoryModel, rel: String, dur: Double) -> MomentModel {
        let abs = MediaStore.shared.absoluteURL(for: rel)
        try? FileManager.default.createDirectory(at: abs.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: abs.path, contents: Data([0x00]))
        let asset = AssetModel(relativePath: rel, durationSeconds: dur, source: .directed)
        let m = MomentModel(source: .directed, asset: asset)
        ctx.insert(m)
        if let _lnk = story.attach(m) { ctx.insert(_lnk) }
        return m
    }

    private func completeAU(_ moment: MomentModel, useful: [(Double, Double)]) {
        let segs = useful.map { "{\"start_time\":\($0.0),\"end_time\":\($0.1),\"why_useful\":\"x\"}" }
            .joined(separator: ",")
        let json = """
        {"moment_id":"\(moment.id.uuidString)","observed":{"summary":"a moment",
         "subjects":[],"events":[],"temporal_order_note":"","useful_segments":[\(segs)]}}
        """
        ctx.insert(MomentUnderstandingModel(
            momentId: moment.id, schemaVersion: "moment_understanding/1",
            framePolicy: "p", promptVersion: "au/1", modelId: "x", nFrames: 24, understandingJSON: json))
    }

    /// A valid, renderable plan over the given Moments: each a straight cut, speed 1.0, keep audio,
    /// output duration <= its source clip length so the deterministic validator passes.
    private func validPlan(_ moments: [MomentModel], format: String = "vertical") -> EditPlanV2 {
        var segs: [EditSegmentV2] = []
        for (i, m) in moments.enumerated() {
            let dur = m.asset?.durationSeconds ?? 5
            let out = min(3.0, max(1.0, dur))
            segs.append(EditSegmentV2(order: i, assetId: m.id.uuidString, sourceStartSeconds: 0,
                                      sourceEndSeconds: out, outputDurationSeconds: out,
                                      speed: 1.0, nativeAudio: "keep", musicAlignment: nil))
        }
        let total = segs.reduce(0) { $0 + $1.outputDurationSeconds }
        return EditPlanV2(schemaVersion: "edit_plan/2", targetDurationSeconds: total,
                          outputFormat: format, musicAssetId: nil, feasible: true, segments: segs)
    }

    private func okResult(_ format: String = "vertical") -> RenderResult {
        let (rel, url) = ("rendered/\(UUID().uuidString).mp4", URL(fileURLWithPath: "/dev/null"))
        return RenderResult(relativePath: rel, url: url, durationSeconds: 6.0,
                            renderSize: CGSize(width: 1080, height: 1920))
    }

    /// Pump the main run loop until the coordinator leaves `isCreating` (terminal state reached) or we time out.
    private func awaitSettled(_ coord: StoryCreationCoordinator, timeout: TimeInterval = 5) async {
        let deadline = Date().addingTimeInterval(timeout)
        while coord.isCreating && Date() < deadline {
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    // MARK: - Happy path

    func test_happyPath_reachesCompleted_withRealPersistedOutput() async throws {
        let s = newStory()
        let m1 = momentWithFile(s, rel: "media/rc-happy-1.mov", dur: 8); completeAU(m1, useful: [(0, 5)])
        let m2 = momentWithFile(s, rel: "media/rc-happy-2.mov", dur: 8); completeAU(m2, useful: [(0, 5)])

        let plan = validPlan([m1, m2])
        let renderer = FakeRenderer(.ok(okResult()))
        let coord = StoryCreationCoordinator(planner: FakePlanner(behavior: .ok(plan)),
                                             renderer: renderer, context: ctx, jobClient: FakeJobClient(.ok(plan)))
        coord.create(for: s)
        await awaitSettled(coord)

        guard case let .completed(output) = coord.state else {
            return XCTFail("expected .completed, got \(coord.state)")
        }
        XCTAssertTrue(renderer.called)
        XCTAssertFalse(coord.isCreating)
        // A REAL persisted output: relative file path + fingerprint + provenance + source ids.
        XCTAssertEqual(output.relativeFilePath?.hasPrefix("rendered/"), true)
        XCTAssertFalse(output.sourceFingerprint.isEmpty)
        XCTAssertEqual(Set(output.sourceMomentIds), Set([m1.id, m2.id]))
        XCTAssertEqual(output.outputFormat, "vertical")
        XCTAssertEqual(output.renderWidth, 1080)
        XCTAssertEqual(output.renderHeight, 1920)
        XCTAssertTrue(output.editPlanProvenance.contains("edit_plan/2"))
        // Persisted onto the Story and status unchanged (Create != Complete).
        XCTAssertTrue(s.generatedOutputs.contains { $0.id == output.id })
        XCTAssertEqual(s.status, .active)
    }

    // Perf milestone (2026-11-18): the standard path renders the VALIDATED PLANNER PLAN as-is. No post-plan
    // cut-boundary refinement may move source in/out (it cost minutes on device and retimed shots, because a
    // changed source span at a fixed output duration is stretched by the renderer).
    func test_standardPath_rendersPlannerCutPointsUnchanged() async throws {
        let s = newStory()
        let m1 = momentWithFile(s, rel: "media/rc-norefine-1.mov", dur: 8); completeAU(m1, useful: [(0, 8)])
        let m2 = momentWithFile(s, rel: "media/rc-norefine-2.mov", dur: 8); completeAU(m2, useful: [(0, 8)])
        let segs = [
            EditSegmentV2(order: 0, assetId: m1.id.uuidString, sourceStartSeconds: 1.25, sourceEndSeconds: 3.5,
                          outputDurationSeconds: 2.25, speed: 1.0, nativeAudio: "keep", musicAlignment: nil),
            EditSegmentV2(order: 1, assetId: m2.id.uuidString, sourceStartSeconds: 2.4, sourceEndSeconds: 4.0,
                          outputDurationSeconds: 1.6, speed: 1.0, nativeAudio: "duck", musicAlignment: nil),
        ]
        let plan = EditPlanV2(schemaVersion: "edit_plan/2", targetDurationSeconds: 3.85, outputFormat: "vertical",
                              musicAssetId: nil, feasible: true, segments: segs)
        let renderer = FakeRenderer(.ok(okResult()))
        let coord = StoryCreationCoordinator(planner: FakePlanner(behavior: .ok(plan)),
                                             renderer: renderer, context: ctx, jobClient: FakeJobClient(.ok(plan)))
        coord.create(for: s)
        await awaitSettled(coord)
        guard case .completed = coord.state else { return XCTFail("expected .completed, got \(coord.state)") }
        let seen = try XCTUnwrap(renderer.seenPlan)
        XCTAssertEqual(seen.segments.count, 2)
        for (a, b) in zip(seen.segments, segs) {
            XCTAssertEqual(a.assetId, b.assetId)
            XCTAssertEqual(a.sourceStartSeconds, b.sourceStartSeconds)
            XCTAssertEqual(a.sourceEndSeconds, b.sourceEndSeconds)
            XCTAssertEqual(a.outputDurationSeconds, b.outputDurationSeconds)
            XCTAssertEqual(a.speed, b.speed)
            XCTAssertEqual(a.nativeAudio, b.nativeAudio)
        }
    }

    // A STALE persisted planJobId (server-side job gone -> poll 404) must NOT dead-end: the coordinator clears
    // the stale handle, resubmits ONE fresh job for the same operation_id, and reaches .completed. Regression
    // for "Couldn't reach the Edit Planner: unexpected status 404".
    func test_staleJobId_404_resubmitsAndCompletes() async throws {
        let s = newStory()
        let m1 = momentWithFile(s, rel: "media/rc-stale-1.mov", dur: 8); completeAU(m1, useful: [(0, 5)])
        let m2 = momentWithFile(s, rel: "media/rc-stale-2.mov", dur: 8); completeAU(m2, useful: [(0, 5)])
        // Simulate a prior session that left a persisted (now-stale) job handle on the Story.
        s.planOperationId = "op-stale"; s.planJobId = "stale-job-gone"; try ctx.save()

        let plan = validPlan([m1, m2])
        let renderer = FakeRenderer(.ok(okResult()))
        let fake = FakeJobClient(.staleThenOk(plan))
        let coord = StoryCreationCoordinator(planner: FakePlanner(behavior: .ok(plan)),
                                             renderer: renderer, context: ctx, jobClient: fake)
        coord.create(for: s)          // reuses the stale planJobId first (reusedExistingJob == true)
        await awaitSettled(coord)

        guard case .completed = coord.state else {
            return XCTFail("expected .completed after stale-job recovery, got \(coord.state)")
        }
        XCTAssertEqual(fake.submitCount, 1, "exactly one fresh submit after the stale 404 (no duplicate)")
        XCTAssertGreaterThanOrEqual(fake.pollCount, 2, "first poll 404'd, second poll on the resubmitted job")
        XCTAssertTrue(renderer.called)
    }

    // MARK: - Planner failures (never fabricate a plan)

    func test_planner503_failsWithoutFabricating() async throws {
        let s = newStory()
        let m = momentWithFile(s, rel: "media/rc-503.mov", dur: 6); completeAU(m, useful: [(0, 4)])
        let renderer = FakeRenderer(.ok(okResult()))
        let coord = StoryCreationCoordinator(planner: FakePlanner(behavior: .fail(.unavailable)),
                                             renderer: renderer, context: ctx, jobClient: FakeJobClient(.failUnavailable))
        coord.create(for: s)
        await awaitSettled(coord)

        guard case .failed = coord.state else { return XCTFail("expected .failed, got \(coord.state)") }
        XCTAssertFalse(renderer.called)                 // no render on a 503
        XCTAssertTrue(s.generatedOutputs.isEmpty)       // nothing persisted — no fabricated montage
    }

    // Regression (dev 2026-11-18, job ad458f5b): after a SERVER-SIDE planning failure, Try again / a new
    // Original Create must submit a NEW job under a NEW operation id, never re-poll the failed job and replay
    // its failure without any new planning.
    func test_retryAfterServerFailure_submitsNewJob_notTheFailedOne() async throws {
        let s = newStory()
        let m = momentWithFile(s, rel: "media/rc-retry-1.mov", dur: 6); completeAU(m, useful: [(0, 5)])
        let jobs = FakeJobClient(.failUnavailable)
        let coord = StoryCreationCoordinator(planner: FakePlanner(behavior: .fail(.unavailable)),
                                             renderer: FakeRenderer(.ok(okResult())), context: ctx, jobClient: jobs)
        coord.create(for: s)
        await awaitSettled(coord)
        guard case .failed = coord.state else { return XCTFail("expected .failed, got \(coord.state)") }
        let failedOp = try XCTUnwrap(jobs.lastOperationId)
        let failedJob = try XCTUnwrap(jobs.polledJobIds.last)
        XCTAssertNil(s.planJobId, "a terminal job's handle must not survive the failure")
        XCTAssertNil(s.planOperationId)

        jobs.behavior = .ok(validPlan([m]))
        coord.retry()
        await awaitSettled(coord)
        guard case .completed = coord.state else { return XCTFail("expected .completed, got \(coord.state)") }
        XCTAssertEqual(jobs.submitCount, 2, "the retry must submit a new job")
        XCTAssertNotEqual(jobs.lastOperationId, failedOp, "with a new operation id")
        XCTAssertNotEqual(jobs.polledJobIds.last, failedJob, "and must not re-poll the failed job")
    }

    // Safety net for Stories that already carry a failed job handle (persisted before the fix above): an
    // Original Create drops it and submits fresh. A job that may still be live is still reused (recovery).
    func test_create_dropsAPersistedFailedJobHandle_butReusesALiveOne() async throws {
        let s = newStory()
        let m = momentWithFile(s, rel: "media/rc-retry-2.mov", dur: 6); completeAU(m, useful: [(0, 5)])
        s.planOperationId = "old-op"; s.planJobId = "old-failed-job"; s.planJobStatus = "failed"
        let jobs = FakeJobClient(.ok(validPlan([m])))
        let coord = StoryCreationCoordinator(planner: FakePlanner(behavior: .ok(validPlan([m]))),
                                             renderer: FakeRenderer(.ok(okResult())), context: ctx, jobClient: jobs)
        coord.create(for: s)
        await awaitSettled(coord)
        guard case .completed = coord.state else { return XCTFail("expected .completed, got \(coord.state)") }
        XCTAssertEqual(jobs.submitCount, 1)
        XCTAssertFalse(jobs.polledJobIds.contains("old-failed-job"))
        XCTAssertNotEqual(jobs.lastOperationId, "old-op")

        XCTAssertFalse(StoryCreationCoordinator.hasStaleTerminalJob(
            { let t = newStory(); t.planOperationId = "op"; t.planJobId = "j"; t.planJobStatus = "running"; return t }(),
            pending: nil), "a running job is live and must be kept for recovery")
    }

    func test_planner422_failsWithReason() async throws {
        let s = newStory()
        let m = momentWithFile(s, rel: "media/rc-422.mov", dur: 6); completeAU(m, useful: [(0, 4)])
        let coord = StoryCreationCoordinator(
            planner: FakePlanner(behavior: .fail(.infeasible("not enough usable footage"))),
            renderer: FakeRenderer(.ok(okResult())), context: ctx)
        coord.create(for: s)
        await awaitSettled(coord)

        guard case let .failed(message) = coord.state else { return XCTFail("expected .failed, got \(coord.state)") }
        XCTAssertTrue(message.contains("not enough usable footage"))   // carries the server reason
        XCTAssertTrue(s.generatedOutputs.isEmpty)
    }

    // MARK: - Invalid plan -> fails at validating, renderer NEVER called

    func test_invalidPlan_missingMoment_failsAtValidating_rendererNotCalled() async throws {
        let s = newStory()
        let m = momentWithFile(s, rel: "media/rc-inv-missing.mov", dur: 6); completeAU(m, useful: [(0, 4)])
        // A plan referencing an id that resolves to no local file.
        let bad = EditPlanV2(schemaVersion: "edit_plan/2", targetDurationSeconds: 3, outputFormat: "vertical",
                             musicAssetId: nil, feasible: true,
                             segments: [EditSegmentV2(order: 0, assetId: UUID().uuidString, sourceStartSeconds: 0,
                                                      sourceEndSeconds: 3, outputDurationSeconds: 3,
                                                      speed: 1.0, nativeAudio: "keep", musicAlignment: nil)])
        let renderer = FakeRenderer(.ok(okResult()))
        let coord = StoryCreationCoordinator(planner: FakePlanner(behavior: .ok(bad)), renderer: renderer, context: ctx, jobClient: FakeJobClient(.ok(bad)))
        coord.create(for: s)
        await awaitSettled(coord)

        guard case .failed = coord.state else { return XCTFail("expected .failed, got \(coord.state)") }
        XCTAssertFalse(renderer.called)                 // validator ran BEFORE AVFoundation
    }

    func test_invalidPlan_speedOutOfRange_failsAtValidating() async throws {
        let s = newStory()
        let m = momentWithFile(s, rel: "media/rc-inv-speed.mov", dur: 10); completeAU(m, useful: [(0, 6)])
        let bad = EditPlanV2(schemaVersion: "edit_plan/2", targetDurationSeconds: 2, outputFormat: "vertical",
                             musicAssetId: nil, feasible: true,
                             segments: [EditSegmentV2(order: 0, assetId: m.id.uuidString, sourceStartSeconds: 0,
                                                      sourceEndSeconds: 4, outputDurationSeconds: 2,
                                                      speed: 3.0, nativeAudio: "keep", musicAlignment: nil)])
        let renderer = FakeRenderer(.ok(okResult()))
        let coord = StoryCreationCoordinator(planner: FakePlanner(behavior: .ok(bad)), renderer: renderer, context: ctx, jobClient: FakeJobClient(.ok(bad)))
        coord.create(for: s)
        await awaitSettled(coord)
        guard case .failed = coord.state else { return XCTFail("expected .failed, got \(coord.state)") }
        XCTAssertFalse(renderer.called)
    }

    func test_invalidPlan_unsupportedTransition_failsAtValidating() async throws {
        let s = newStory()
        let m = momentWithFile(s, rel: "media/rc-inv-trans.mov", dur: 10); completeAU(m, useful: [(0, 6)])
        let bad = EditPlanV2(schemaVersion: "edit_plan/2", targetDurationSeconds: 3, outputFormat: "vertical",
                             musicAssetId: nil, feasible: true,
                             segments: [EditSegmentV2(order: 0, assetId: m.id.uuidString, sourceStartSeconds: 0,
                                                      sourceEndSeconds: 3, outputDurationSeconds: 3, speed: 1.0,
                                                      nativeAudio: "keep", musicAlignment: nil,
                                                      transition: Transition(type: "wipe", durationSeconds: 0.3))])
        let renderer = FakeRenderer(.ok(okResult()))
        let coord = StoryCreationCoordinator(planner: FakePlanner(behavior: .ok(bad)), renderer: renderer, context: ctx, jobClient: FakeJobClient(.ok(bad)))
        coord.create(for: s)
        await awaitSettled(coord)
        guard case .failed = coord.state else { return XCTFail("expected .failed, got \(coord.state)") }
        XCTAssertFalse(renderer.called)
    }

    /// Direct unit coverage of the static validator (no async orchestration).
    func test_validator_direct_cases() {
        let id = UUID()
        let media = [MomentMedia(momentId: id, relativePath: "media/x.mov", durationSeconds: 6)]
        let resolver: (String) -> URL? = { $0.lowercased() == id.uuidString.lowercased() ? URL(fileURLWithPath: "/x") : nil }
        func plan(_ seg: EditSegmentV2, feasible: Bool = true) -> EditPlanV2 {
            EditPlanV2(schemaVersion: "edit_plan/2", targetDurationSeconds: seg.outputDurationSeconds,
                       outputFormat: "vertical", musicAssetId: nil, feasible: feasible, segments: [seg])
        }
        // valid
        XCTAssertNil(StoryCreationCoordinator.validate(
            plan: plan(EditSegmentV2(order: 0, assetId: id.uuidString, sourceStartSeconds: 0, sourceEndSeconds: 3,
                                     outputDurationSeconds: 3, speed: 1.0, nativeAudio: "keep", musicAlignment: nil)),
            resolver: resolver, includedMedia: media))
        // infeasible flag
        XCTAssertNotNil(StoryCreationCoordinator.validate(
            plan: plan(EditSegmentV2(order: 0, assetId: id.uuidString, sourceStartSeconds: 0, sourceEndSeconds: 3,
                                     outputDurationSeconds: 3, speed: 1.0, nativeAudio: "keep", musicAlignment: nil),
                       feasible: false),
            resolver: resolver, includedMedia: media))
        // bad source range
        XCTAssertNotNil(StoryCreationCoordinator.validate(
            plan: plan(EditSegmentV2(order: 0, assetId: id.uuidString, sourceStartSeconds: 3, sourceEndSeconds: 1,
                                     outputDurationSeconds: 2, speed: 1.0, nativeAudio: "keep", musicAlignment: nil)),
            resolver: resolver, includedMedia: media))
        // bad native audio
        XCTAssertNotNil(StoryCreationCoordinator.validate(
            plan: plan(EditSegmentV2(order: 0, assetId: id.uuidString, sourceStartSeconds: 0, sourceEndSeconds: 3,
                                     outputDurationSeconds: 3, speed: 1.0, nativeAudio: "boost", musicAlignment: nil)),
            resolver: resolver, includedMedia: media))
    }

    // MARK: - Duplicate-job guard

    func test_duplicateGuard_refusesSecondConcurrentCreation() async throws {
        let s = newStory()
        let m = momentWithFile(s, rel: "media/rc-dup.mov", dur: 8); completeAU(m, useful: [(0, 5)])
        let renderer = FakeRenderer(.blockUntilCancel)      // keep the first run in-flight
        let coord = StoryCreationCoordinator(planner: FakePlanner(behavior: .ok(validPlan([m]))),
                                             renderer: renderer, context: ctx, jobClient: FakeJobClient(.ok(validPlan([m]))))
        coord.create(for: s)
        // let it get into the blocking render
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertTrue(coord.isCreating)
        // second call must be refused — it does not start a second job
        coord.create(for: s)
        XCTAssertTrue(coord.isCreating)
        // clean up: cancel the blocked run
        coord.cancel()
        await awaitSettled(coord)
        XCTAssertEqual(coord.state, .cancelled)
    }

    // MARK: - Cancellation

    func test_cancellation_landsInCancelled_withNoCompletedOutput() async throws {
        let s = newStory()
        let m = momentWithFile(s, rel: "media/rc-cancel.mov", dur: 8); completeAU(m, useful: [(0, 5)])
        let renderer = FakeRenderer(.blockUntilCancel)
        let coord = StoryCreationCoordinator(planner: FakePlanner(behavior: .ok(validPlan([m]))),
                                             renderer: renderer, context: ctx, jobClient: FakeJobClient(.ok(validPlan([m]))))
        coord.create(for: s)
        try? await Task.sleep(nanoseconds: 20_000_000)
        coord.cancel()
        await awaitSettled(coord)

        XCTAssertEqual(coord.state, .cancelled)
        XCTAssertFalse(coord.isCreating)
        XCTAssertTrue(s.generatedOutputs.isEmpty)       // Moments preserved; no completed output persisted
        XCTAssertEqual(s.moments.count, 1)
    }

    // MARK: - Missing prerequisite -> honest failure

    func test_noUsableMoments_failsHonestly() async throws {
        let s = newStory()   // no Moments at all
        let renderer = FakeRenderer(.ok(okResult()))
        let coord = StoryCreationCoordinator(planner: FakePlanner(behavior: .ok(validPlan([]))),
                                             renderer: renderer, context: ctx, jobClient: FakeJobClient(.ok(validPlan([]))))
        coord.create(for: s)
        await awaitSettled(coord)
        guard case .failed = coord.state else { return XCTFail("expected .failed, got \(coord.state)") }
        XCTAssertFalse(renderer.called)                 // never even reached planning's render
    }

    // MARK: - Staleness fingerprint

    func test_fingerprint_equalForSameSet_orderIndependent() {
        let s = newStory()
        let a = momentWithFile(s, rel: "media/fp-a.mov", dur: 5)
        let b = momentWithFile(s, rel: "media/fp-b.mov", dur: 5)
        let f1 = StoryCreationCoordinator.fingerprint(for: [a.id, b.id], story: s)
        let f2 = StoryCreationCoordinator.fingerprint(for: [b.id, a.id], story: s)   // reversed order
        XCTAssertEqual(f1, f2)                                                        // sorted set -> order-independent
    }

    func test_fingerprint_differsWhenAssetRelativePathChanges() {
        let s = newStory()
        let a = momentWithFile(s, rel: "media/fp-rel-1.mov", dur: 5)
        let before = StoryCreationCoordinator.fingerprint(for: [a.id], story: s)
        // Replace the media under the SAME Moment id (new relativePath) -> must invalidate.
        a.asset?.relativePath = "media/fp-rel-2.mov"
        let after = StoryCreationCoordinator.fingerprint(for: [a.id], story: s)
        XCTAssertNotEqual(before, after)
    }

    func test_fingerprint_differsWhenAssetDurationChanges() {
        let s = newStory()
        let a = momentWithFile(s, rel: "media/fp-dur.mov", dur: 5)
        let before = StoryCreationCoordinator.fingerprint(for: [a.id], story: s)
        a.asset?.durationSeconds = 9.0                 // re-trim under an unchanged Moment id
        let after = StoryCreationCoordinator.fingerprint(for: [a.id], story: s)
        XCTAssertNotEqual(before, after)
    }

    func test_fingerprint_differsOnAddAndRemoveMoment() {
        let s = newStory()
        let a = momentWithFile(s, rel: "media/fp-set-a.mov", dur: 5)
        let f1 = StoryCreationCoordinator.fingerprint(for: [a.id], story: s)
        let b = momentWithFile(s, rel: "media/fp-set-b.mov", dur: 5)
        let f2 = StoryCreationCoordinator.fingerprint(for: [a.id, b.id], story: s)   // added
        XCTAssertNotEqual(f1, f2)
        let f3 = StoryCreationCoordinator.fingerprint(for: [b.id], story: s)         // removed a
        XCTAssertNotEqual(f2, f3)
        XCTAssertNotEqual(f1, f3)
    }

    func test_isOutputStale_tracksCurrentStory() {
        let s = newStory()
        let a = momentWithFile(s, rel: "media/stale-a.mov", dur: 5)
        let fp = StoryCreationCoordinator.fingerprint(for: [a.id], story: s)
        let output = GeneratedOutputModel(title: "t", durationSeconds: 3, momentIds: [a.id],
                                          relativeFilePath: "rendered/x.mp4", sourceMomentIds: [a.id],
                                          sourceFingerprint: fp)
        XCTAssertFalse(StoryCreationCoordinator.isOutputStale(output: output, story: s))
        a.asset?.relativePath = "media/stale-a-REPLACED.mov"
        XCTAssertTrue(StoryCreationCoordinator.isOutputStale(output: output, story: s))
    }

    // R7 regression: "Moment N" numbering for Customize/Revise must come from the PLANNER-USABLE set (local
    // The PLANNER PAYLOAD set (usableNumberedMoments) is local-file + completed-AU only — a cloud-only shell or
    // an un-analyzed Moment is not in moments[]. (This is the planner input filter, NOT the picker numbering.)
    func test_usableNumbering_excludesCloudOnlyAndNoAUMoments() {
        let s = newStory()
        let m1 = momentWithFile(s, rel: "media/num-1.mov", dur: 6); completeAU(m1, useful: [(0, 4)])  // usable
        let m2 = momentWithFile(s, rel: "media/num-2.mov", dur: 6)                                    // file but NO AU
        // A cloud-only shell: asset present but NO local file on disk + evicted (R7-C shape).
        let shellAsset = AssetModel(relativePath: "media/evicted-shell.mov", durationSeconds: 6, source: .directed)
        shellAsset.localAvailability = .evicted
        let m3 = MomentModel(source: .directed, asset: shellAsset)
        ctx.insert(shellAsset); ctx.insert(m3)
        if let lnk = s.attach(m3) { ctx.insert(lnk) }
        completeAU(m3, useful: [(0, 4)])   // has AU but no local bytes -> still not usable
        try? ctx.save()

        let usable = EditPlanRequestBuilder.usableNumberedMoments(for: s, context: ctx)
        XCTAssertEqual(usable.map { $0.id }, [m1.id], "planner payload = only Moments with BOTH a local file AND completed AU")
        _ = m2
    }

    // Owner P0: the PICKER / "Moment N" numbering must include EVERY linked Moment — cloud-only included — by
    // stable StoryMomentLink order, with a localAvailable flag for the badge (never hidden, never renumbered by
    // availability). This is what makes "Moment N" the same Moment on every device.
    func test_pickerNumbering_includesAllLinkedMomentsWithAvailabilityFlag() {
        let s = newStory()
        let m1 = momentWithFile(s, rel: "media/all-1.mov", dur: 6); completeAU(m1, useful: [(0, 4)])  // local
        // Cloud-only shell (no local bytes) — must STILL be numbered.
        let shellAsset = AssetModel(relativePath: "media/all-cloud.mov", durationSeconds: 6, source: .directed)
        shellAsset.localAvailability = .evicted
        let m2 = MomentModel(source: .directed, asset: shellAsset)
        ctx.insert(shellAsset); ctx.insert(m2)
        if let lnk = s.attach(m2) { ctx.insert(lnk) }
        try? ctx.save()

        let numbering = StoryMomentNumbering(story: s.moments)
        XCTAssertEqual(numbering.count, 2, "ALL linked Moments are numbered, cloud-only included")
        XCTAssertEqual(numbering.id(forNumber: 1), m1.id)
        XCTAssertEqual(numbering.id(forNumber: 2), m2.id, "cloud-only Moment keeps its stable number")
        XCTAssertEqual(numbering.items.first { $0.id == m1.id }?.localAvailable, true)
        XCTAssertEqual(numbering.items.first { $0.id == m2.id }?.localAvailable, false, "cloud-only -> cloud badge")
    }

    // invalid_after_repair ROOT-CAUSE regression: a directive referencing a Moment NOT in the planner payload
    // (no AU yet, or cloud-only, or stale) is caught by the preflight so the app blocks honestly instead of
    // submitting a doomed request. Proven against the real validator that such a directive -> invalid_after_repair.
    func test_directiveEligibility_classifiesIneligibleReferences() throws {
        let s = newStory()
        let mOK = momentWithFile(s, rel: "media/elig-ok.mov", dur: 6); completeAU(mOK, useful: [(0, 4)])  // file+AU
        let mNoAU = momentWithFile(s, rel: "media/elig-noau.mov", dur: 6)                                 // file, NO AU
        // Cloud-only shell (no local bytes, backed up) -> restorable.
        let shell = AssetModel(relativePath: "media/elig-cloud.mov", durationSeconds: 6, source: .directed)
        shell.localAvailability = .evicted
        let mCloud = MomentModel(source: .directed, asset: shell); mCloud.cloudMediaId = "cm-x"
        ctx.insert(shell); ctx.insert(mCloud); if let l = s.attach(mCloud) { ctx.insert(l) }
        try ctx.save()

        var d = ResolvedDirectives(); d.opening = mNoAU.id; d.mustInclude = [mCloud.id]
        s.creativeDirectivesJSON = d.toWireJSON(); try ctx.save()
        let e = EditPlanRequestBuilder.directiveEligibility(for: s, context: ctx)
        XCTAssertFalse(e.allEligible)
        XCTAssertEqual(e.ineligibleNeedsAU, [mNoAU.id], "a local-but-unanalyzed referenced Moment needs AU")
        XCTAssertEqual(e.ineligibleNeedsRestore, [mCloud.id], "a cloud-only referenced Moment needs restore")

        var d2 = ResolvedDirectives(); d2.opening = mOK.id
        s.creativeDirectivesJSON = d2.toWireJSON(); try ctx.save()
        XCTAssertTrue(EditPlanRequestBuilder.directiveEligibility(for: s, context: ctx).allEligible)
    }

    // MARK: - Music-ready seam

    func test_noMusic_threadsNilSoundtrack() async throws {
        let s = newStory()
        let m = momentWithFile(s, rel: "media/rc-nomusic.mov", dur: 8); completeAU(m, useful: [(0, 5)])
        let renderer = FakeRenderer(.ok(okResult()))
        let coord = StoryCreationCoordinator(planner: FakePlanner(behavior: .ok(validPlan([m]))),
                                             renderer: renderer, context: ctx, jobClient: FakeJobClient(.ok(validPlan([m]))))   // no music params -> all nil
        coord.create(for: s)
        await awaitSettled(coord)
        guard case .completed = coord.state else { return XCTFail("expected .completed, got \(coord.state)") }
        XCTAssertNil(renderer.seenSoundtrackURL)        // R-c: nil soundtrack threaded
        XCTAssertNil(renderer.seenMusicAnalysis)
    }

    func test_futureMusic_soundtrackURLThreadsIntoMediaEngineInputs() async throws {
        let s = newStory()
        let m = momentWithFile(s, rel: "media/rc-music.mov", dur: 8); completeAU(m, useful: [(0, 5)])
        let soundtrack = URL(fileURLWithPath: "/tmp/soundtrack.m4a")
        let analysis = MusicAnalysisV1(durationSeconds: 20, bpm: 120, tempoReliable: true,
                                       beats: [0, 0.5], downbeats: [0], highlightWindow: nil)
        let renderer = FakeRenderer(.ok(okResult()))
        let coord = StoryCreationCoordinator(planner: FakePlanner(behavior: .ok(validPlan([m]))),
                                             renderer: renderer, context: ctx, jobClient: FakeJobClient(.ok(validPlan([m]))),
                                             musicAnalysis: analysis, soundtrackURL: soundtrack)
        coord.create(for: s)
        await awaitSettled(coord)
        guard case .completed = coord.state else { return XCTFail("expected .completed, got \(coord.state)") }
        XCTAssertEqual(renderer.seenSoundtrackURL, soundtrack)      // future-music seam threads through
        XCTAssertNotNil(renderer.seenMusicAnalysis)
    }

    // MARK: - P0 recovery (Phases 1-3, 5)

    /// A deliberate create writes ONE durable pending row (phase plan_ready->deleted on save) and leaves none
    /// behind on success (exactly-once). Covers Phase 1 persistence + Phase 3 finalize.
    func test_recovery_successDeletesPendingRow_exactlyOnce() async throws {
        let s = newStory()
        let m1 = momentWithFile(s, rel: "media/rec-1.mov", dur: 8); completeAU(m1, useful: [(0, 5)])
        let plan = validPlan([m1])
        let coord = StoryCreationCoordinator(planner: FakePlanner(behavior: .ok(plan)),
                                             renderer: FakeRenderer(.ok(okResult())), context: ctx,
                                             jobClient: FakeJobClient(.ok(plan)))
        coord.create(for: s)
        await awaitSettled(coord)
        guard case .completed = coord.state else { return XCTFail("expected .completed, got \(coord.state)") }
        // Exactly-once: the saved output means NO recoverable pending row remains.
        let rows = try ctx.fetch(FetchDescriptor<PendingOperationModel>())
        XCTAssertTrue(rows.allSatisfy { !$0.isRecoverable } || rows.isEmpty,
                      "a saved operation must leave no recoverable pending row")
        XCTAssertFalse(coord.hasRecoverablePendingOperation(storyId: s.id))
        XCTAssertEqual(s.generatedOutputs.count, 1)
    }

    /// Phase 3 render-resume: a pending row at plan_ready with a saved plan renders DIRECTLY (no poll, no new
    /// submit) and produces exactly one version. Simulates reopen after the plan completed while backgrounded.
    func test_recovery_renderResumeFromSavedPlan_noNewInference() async throws {
        let s = newStory()
        let m1 = momentWithFile(s, rel: "media/rec-pr-1.mov", dur: 8); completeAU(m1, useful: [(0, 5)])
        let plan = validPlan([m1])
        let planJSON = String(data: try StoryContractCoding.encoder().encode(plan), encoding: .utf8)!
        // Seed a completed-but-unrendered operation, as a background completion would have left it.
        let op = PendingOperationModel(storyId: s.id, operationId: "op-pr", jobId: "job-pr",
                                       operationType: "another_version", phase: "plan_ready",
                                       jobStatus: "completed", planJSON: planJSON,
                                       outputFormat: "vertical")
        ctx.insert(op); try ctx.save()

        let jobClient = FakeJobClient(.failUnavailable)   // would FAIL if the resume (wrongly) re-polled/submitted
        let coord = StoryCreationCoordinator(planner: FakePlanner(behavior: .fail(.unavailable)),
                                             renderer: FakeRenderer(.ok(okResult())), context: ctx,
                                             jobClient: jobClient)
        XCTAssertTrue(coord.resumePendingOperation(for: s))
        await awaitSettled(coord)
        guard case .completed = coord.state else { return XCTFail("expected .completed, got \(coord.state)") }
        XCTAssertEqual(jobClient.submitCount, 0, "render-resume must NOT submit a new job")
        XCTAssertEqual(s.generatedOutputs.count, 1, "exactly one recovered version")
        XCTAssertFalse(coord.hasRecoverablePendingOperation(storyId: s.id))
    }

    /// Amendment: render-resume from a saved plan works for ALL THREE operation types (original /
    /// another_version / revision) — one shared lifecycle, keyed on operationType, not hardcoded to Explore.
    func test_recovery_renderResume_allOperationTypes() async throws {
        for opType in ["original", "another_version", "revision"] {
            let s = newStory()
            let m1 = momentWithFile(s, rel: "media/rec-\(opType)-1.mov", dur: 8); completeAU(m1, useful: [(0, 5)])
            let plan = validPlan([m1])
            let planJSON = String(data: try StoryContractCoding.encoder().encode(plan), encoding: .utf8)!
            let op = PendingOperationModel(storyId: s.id, operationId: "op-\(opType)", jobId: "job-\(opType)",
                                           operationType: opType, phase: "plan_ready",
                                           jobStatus: "completed", planJSON: planJSON, outputFormat: "vertical")
            ctx.insert(op); try ctx.save()
            let jobClient = FakeJobClient(.failUnavailable)   // fails if resume wrongly re-polls/submits
            let coord = StoryCreationCoordinator(planner: FakePlanner(behavior: .fail(.unavailable)),
                                                 renderer: FakeRenderer(.ok(okResult())), context: ctx,
                                                 jobClient: jobClient)
            XCTAssertTrue(coord.resumePendingOperation(for: s), "\(opType) should resume")
            await awaitSettled(coord)
            guard case .completed(let out) = coord.state else {
                return XCTFail("\(opType): expected .completed, got \(coord.state)")
            }
            XCTAssertEqual(jobClient.submitCount, 0, "\(opType): render-resume must not submit")
            XCTAssertEqual(out.operationType, opType, "\(opType): operationType preserved on the recovered output")
            XCTAssertEqual(s.generatedOutputs.count, 1, "\(opType): exactly one recovered version")
            XCTAssertFalse(coord.hasRecoverablePendingOperation(storyId: s.id))
        }
    }

    /// Amendment: a queued/running resume (no saved plan yet) RESUMES POLLING the existing job and never
    /// submits a second one — the directives/context already live in the server-side job.
    func test_recovery_queuedResume_reusesJob_noResubmit() async throws {
        let s = newStory()
        let m1 = momentWithFile(s, rel: "media/rec-q-1.mov", dur: 8); completeAU(m1, useful: [(0, 5)])
        let plan = validPlan([m1])
        // A pending op still at 'planning' with NO saved plan -> resume must poll the existing job.
        let op = PendingOperationModel(storyId: s.id, operationId: "op-q", jobId: "job-q",
                                       operationType: "revision", phase: "planning",
                                       jobStatus: "running", outputFormat: "vertical")
        ctx.insert(op); try ctx.save()
        s.planOperationId = "op-q"; s.planJobId = "job-q"; try ctx.save()   // recovery seam
        let jobClient = FakeJobClient(.ok(plan))   // the existing job completes when polled
        let coord = StoryCreationCoordinator(planner: FakePlanner(behavior: .ok(plan)),
                                             renderer: FakeRenderer(.ok(okResult())), context: ctx,
                                             jobClient: jobClient)
        XCTAssertTrue(coord.resumePendingOperation(for: s))
        await awaitSettled(coord)
        guard case .completed = coord.state else { return XCTFail("expected .completed, got \(coord.state)") }
        XCTAssertEqual(jobClient.submitCount, 0, "queued-resume must poll the existing job, not submit a new one")
        XCTAssertEqual(s.generatedOutputs.count, 1)
    }

    /// Prod 2026-12-04: a visual-first resume of an ALREADY SUBMITTED job re-ran frame preparation for every
    /// clip before polling, so a finished plan was never fetched. Resume must poll only: no evidence work, no
    /// sheets, no submit.
    func test_recovery_visualFirstResume_skipsEvidencePrep_pollsOnly() async throws {
        let s = newStory()
        s.editingApproachExplicit = EditingApproach.visualFirst.rawValue
        let m1 = momentWithFile(s, rel: "media/rec-vf-1.mov", dur: 8); completeAU(m1, useful: [(0, 5)])
        let plan = validPlan([m1])
        let op = PendingOperationModel(storyId: s.id, operationId: "op-vf", jobId: "job-vf",
                                       operationType: "original", phase: "planning",
                                       jobStatus: "running", outputFormat: "vertical")
        ctx.insert(op); try ctx.save()
        s.planOperationId = "op-vf"; s.planJobId = "job-vf"; try ctx.save()
        var evidenceCalls = 0
        let jobClient = FakeJobClient(.ok(plan))
        let coord = StoryCreationCoordinator(planner: FakePlanner(behavior: .ok(plan)),
                                             renderer: FakeRenderer(.ok(okResult())), context: ctx,
                                             jobClient: jobClient,
                                             evidenceFetch: { _ in evidenceCalls += 1; return nil },
                                             sourceRestore: { _ in evidenceCalls += 1; return ([:], []) })
        XCTAssertTrue(coord.resumePendingOperation(for: s))
        await awaitSettled(coord)
        guard case .completed = coord.state else { return XCTFail("expected .completed, got \(coord.state)") }
        XCTAssertEqual(evidenceCalls, 0, "a resume of a submitted job must not prepare visual evidence again")
        XCTAssertEqual(jobClient.submitCount, 0)
        XCTAssertEqual(jobClient.polledJobIds.first, "job-vf")
    }

    /// The Story banner's Cancel ends a background attempt for good: rows gone (no foreground pass resumes it)
    /// and the Story's job handles cleared (the next create cannot reuse the cancelled job).
    func test_cancelPendingOperation_dropsRowsAndHandles() async throws {
        let s = newStory()
        let op = PendingOperationModel(storyId: s.id, operationId: "op-c", jobId: "job-c",
                                       operationType: "another_version", phase: "planning",
                                       jobStatus: "running", outputFormat: "vertical")
        ctx.insert(op); try ctx.save()
        s.planOperationId = "op-c"; s.planJobId = "job-c"; s.planJobStatus = "running"; try ctx.save()
        let coord = StoryCreationCoordinator(planner: FakePlanner(behavior: .fail(.unavailable)),
                                             renderer: FakeRenderer(.ok(okResult())), context: ctx,
                                             jobClient: FakeJobClient(.failUnavailable))
        XCTAssertTrue(coord.hasRecoverablePendingOperation(storyId: s.id))
        coord.cancelPendingOperation(story: s)
        XCTAssertFalse(coord.hasRecoverablePendingOperation(storyId: s.id))
        XCTAssertNil(s.planJobId)
        XCTAssertNil(s.planOperationId)
    }

    /// LOST REPLY (dev 2026-11-12): the POST reached the server but its 202 never reached the phone, so the row
    /// was left at "submitting" with NO job id. Reopening must re-send the cached bytes (same operation id ->
    /// the SAME server job), adopt the job id and poll it — never a fresh inference — and drop the cached bytes.
    func test_recovery_lostReply_resendsCachedSubmitThenPollsSameJob() async throws {
        let s = newStory()
        let m1 = momentWithFile(s, rel: "media/rec-lost-1.mov", dur: 8); completeAU(m1, useful: [(0, 5)])
        let plan = validPlan([m1])
        let opId = "op-lost-\(UUID().uuidString)"
        let op = PendingOperationModel(storyId: s.id, operationId: opId, jobId: nil,
                                       operationType: "another_version", phase: "submitting",
                                       outputFormat: "vertical")
        ctx.insert(op); try ctx.save()
        s.planOperationId = opId; try ctx.save()
        PendingJobSubmitStore.save(PreparedJobSubmit(body: Data("multipart".utf8), boundary: "b"), operationId: opId)
        defer { PendingJobSubmitStore.remove(operationId: opId) }
        let jobClient = FakeJobClient(.ok(plan))
        let coord = StoryCreationCoordinator(planner: FakePlanner(behavior: .ok(plan)),
                                             renderer: FakeRenderer(.ok(okResult())), context: ctx,
                                             jobClient: jobClient)
        XCTAssertTrue(coord.hasRecoverablePendingOperation(storyId: s.id), "a lost-reply attempt is recoverable")
        XCTAssertTrue(coord.resumePendingOperation(for: s))
        await awaitSettled(coord)
        XCTAssertEqual(jobClient.submitPreparedCount, 1, "re-sends the cached bytes exactly once")
        XCTAssertEqual(jobClient.submitCount, 0, "never builds a NEW submit (no second inference)")
        XCTAssertGreaterThanOrEqual(jobClient.pollCount, 1, "then polls the recovered job")
        XCTAssertFalse(PendingJobSubmitStore.exists(operationId: opId), "cached bytes dropped once the job id is known")
    }

    func test_recovery_noJobIdAndNoCachedSubmit_isNotRecoverable() async throws {
        let s = newStory()
        let op = PendingOperationModel(storyId: s.id, operationId: "op-none-\(UUID().uuidString)", jobId: nil,
                                       operationType: "another_version", phase: "submitting",
                                       outputFormat: "vertical")
        ctx.insert(op); try ctx.save()
        let coord = StoryCreationCoordinator(planner: FakePlanner(behavior: .ok(validPlan([]))),
                                             renderer: FakeRenderer(.ok(okResult())), context: ctx,
                                             jobClient: FakeJobClient(.failUnavailable))
        XCTAssertFalse(coord.hasRecoverablePendingOperation(storyId: s.id))
        XCTAssertFalse(coord.resumePendingOperation(for: s))
    }

    /// Phase 5: a deliberate Create Another Version while a recoverable op exists ABANDONS the stale op (no two
    /// non-terminal operations -> no duplicate expensive jobs).
    func test_phase5_deliberateCreateAbandonsStalePending() async throws {
        let s = newStory()
        let m1 = momentWithFile(s, rel: "media/rec-ab-1.mov", dur: 8); completeAU(m1, useful: [(0, 5)])
        let parentPlan = validPlan([m1])
        // First, a completed original so there's a parent to Explore from.
        let c0 = StoryCreationCoordinator(planner: FakePlanner(behavior: .ok(parentPlan)),
                                          renderer: FakeRenderer(.ok(okResult())), context: ctx,
                                          jobClient: FakeJobClient(.ok(parentPlan)))
        c0.create(for: s); await awaitSettled(c0)
        guard case .completed(let parent) = c0.state else { return XCTFail("parent create failed") }

        // Seed a stale recoverable pending op (as if a prior another_version was interrupted).
        let stale = PendingOperationModel(storyId: s.id, operationId: "op-stale", jobId: "job-stale",
                                          operationType: "another_version", phase: "planning")
        ctx.insert(stale); try ctx.save()
        XCTAssertTrue(c0.hasRecoverablePendingOperation(storyId: s.id))

        // Deliberate new version must abandon the stale op.
        let c1 = StoryCreationCoordinator(planner: FakePlanner(behavior: .ok(parentPlan)),
                                          renderer: FakeRenderer(.ok(okResult())), context: ctx,
                                          jobClient: FakeJobClient(.ok(parentPlan)))
        c1.createAnotherVersion(for: s, from: parent)
        await awaitSettled(c1)
        let staleRows = try ctx.fetch(FetchDescriptor<PendingOperationModel>())
            .filter { $0.operationId == "op-stale" }
        XCTAssertTrue(staleRows.isEmpty, "the stale pending op must be abandoned by a deliberate new version")
    }

    /// Phase 5: a failed operation keeps its pending row (phase not saved) with a failure category, so reopen
    /// surfaces the failure honestly rather than silently losing it.
    func test_recovery_failureKeepsRowWithCategory() async throws {
        let s = newStory()
        let m1 = momentWithFile(s, rel: "media/rec-f-1.mov", dur: 8); completeAU(m1, useful: [(0, 5)])
        let coord = StoryCreationCoordinator(planner: FakePlanner(behavior: .fail(.unavailable)),
                                             renderer: FakeRenderer(.ok(okResult())), context: ctx,
                                             jobClient: FakeJobClient(.failInfeasible("too much material")))
        coord.create(for: s)
        await awaitSettled(coord)
        guard case .failed = coord.state else { return XCTFail("expected .failed, got \(coord.state)") }
        let rows = try ctx.fetch(FetchDescriptor<PendingOperationModel>()).filter { $0.storyId == s.id }
        XCTAssertEqual(rows.first?.failureCategory, "material_infeasible")
    }

    // MARK: - P1-F pre-beta: cloud-only Moments get planning-time visual evidence (real coordinator wiring)

    /// A local Moment backed by a REAL (synthetic) video at its MediaStore path, so extraction genuinely runs.
    private func realLocalMoment(_ story: StoryModel, video: URL, tag: String) throws -> MomentModel {
        let rel = "media/p1f-\(tag)-\(UUID().uuidString).mov"
        let abs = MediaStore.shared.absoluteURL(for: rel)
        try FileManager.default.createDirectory(at: abs.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: video, to: abs)
        let m = MomentModel(source: .directed, asset: AssetModel(relativePath: rel, durationSeconds: 8, source: .directed))
        ctx.insert(m); if let l = story.attach(m) { ctx.insert(l) }
        completeAU(m, useful: [(0, 5)])
        return m
    }

    /// A cloud-only Moment: original evicted (no file), backed up and verified, AU done, duration from metadata.
    private func cloudOnlyMoment(_ story: StoryModel, tag: String) -> MomentModel {
        let shell = AssetModel(relativePath: "media/p1f-cloud-\(tag)-\(UUID().uuidString).mov", durationSeconds: 8, source: .directed)
        shell.localAvailability = .evicted
        let m = MomentModel(source: .directed, asset: shell)
        m.cloudMediaId = "cm-\(tag)"; m.cloudStateRaw = "cloud_verified"
        ctx.insert(shell); ctx.insert(m); if let l = story.attach(m) { ctx.insert(l) }
        completeAU(m, useful: [(0, 5)])
        return m
    }

    private func cachedFrames() -> [AUExtractedFrame] {
        (0..<6).map { AUExtractedFrame(jpeg: SyntheticMedia.tinyJPEG(gray: CGFloat($0) / 6), tMs: $0 * 1_000) }
    }

    func test_p1f_cloudOnlyMoments_getEvidence_hitNeedsNoRestore_missIsRestored_unrestorableIsAccounted() async throws {
        let video = try await SyntheticMedia.makeVideo(seconds: 8)
        defer { try? FileManager.default.removeItem(at: video) }
        let s = newStory()
        let local = try realLocalMoment(s, video: video, tag: "local")
        let hit = cloudOnlyMoment(s, tag: "hit")        // cached package, original evicted
        let miss = cloudOnlyMoment(s, tag: "miss")      // no package, original evicted but restorable
        let gone = cloudOnlyMoment(s, tag: "gone")      // no package, original not restorable
        try ctx.save()

        var restoreAsked: [UUID] = []
        var fetchAsked: [UUID] = []
        let plan = validPlan([local])
        let fake = FakeJobClient(.ok(plan))
        let coord = StoryCreationCoordinator(
            planner: FakePlanner(behavior: .ok(plan)), renderer: FakeRenderer(.ok(okResult())),
            context: ctx, jobClient: fake,
            evidenceFetch: { ref in fetchAsked.append(ref.momentId); return ref.momentId == hit.id ? self.cachedFrames() : nil },
            sourceRestore: { ids in restoreAsked = ids; return ([miss.id: video], [gone.id]) })
        coord.create(for: s)
        await awaitSettled(coord)

        // The cloud-only Moments are in the eligible set, so EVERY eligible Moment was offered the cache.
        XCTAssertEqual(Set(fetchAsked), [local.id, hit.id, miss.id, gone.id])
        // R6 restore only for cache MISSES that are not local: never the cache hit, never the local Moment.
        XCTAssertEqual(Set(restoreAsked), [miss.id, gone.id])
        // Sheets reached the planner for the local Moment, the cache-hit cloud-only Moment, and the restored one.
        XCTAssertEqual(Set(fake.lastSheets.map { $0.momentId }), [local.id, hit.id, miss.id])
        XCTAssertLessThanOrEqual(MultimodalVisualBudget.wireBytes(fake.lastSheets), VisualBudgetLimits().maxTotalImageBytes)
        // Truthful accounting: 4 eligible, 3 sheeted, the unrestorable one reported (not claimed analyzed).
        let acct = try XCTUnwrap(fake.lastEvidenceAccounting)
        XCTAssertEqual(acct["eligible"] as? Int, 4)
        XCTAssertEqual(acct["sheeted"] as? Int, 3)
        XCTAssertEqual(acct["missing_sheet"] as? Int, 1)
        XCTAssertEqual(acct["eligible_without_sheet_ids"] as? [String], [gone.id.uuidString.lowercased()])
        XCTAssertEqual((acct["sheet_miss_by_reason"] as? [String: Int])?["unrestorable"], 1)
        XCTAssertEqual(acct["reconciles"] as? Bool, true)
        guard case .completed = coord.state else { return XCTFail("expected .completed, got \(coord.state)") }
    }

    func test_p1f_originalCreate_usesTheAttemptsEditorialType_notTheStoryLegacySeed() async throws {
        let video = try await SyntheticMedia.makeVideo(seconds: 8)
        defer { try? FileManager.default.removeItem(at: video) }
        for (legacyMode, expected) in [("full", EvidenceVideoType.fullStory), ("highlights", .highlights)] {
            let s = newStory(); s.editorialMode = legacyMode
            let m = try realLocalMoment(s, video: video, tag: "type"); try ctx.save()
            var seen: [EvidenceVideoType] = []
            let plan = validPlan([m])
            let coord = StoryCreationCoordinator(
                planner: FakePlanner(behavior: .ok(plan)), renderer: FakeRenderer(.ok(okResult())),
                context: ctx, jobClient: FakeJobClient(.ok(plan)),
                evidenceFetch: { ref in seen.append(ref.guidance.videoType); return nil },
                sourceRestore: { _ in ([:], []) })
            coord.create(for: s)
            await awaitSettled(coord)
            XCTAssertEqual(seen, [expected], "legacy seed \(legacyMode)")
        }
    }

    func test_p1f_exploreTypeSwitch_followsTheRequestedType_notTheStorySeed() async throws {
        let video = try await SyntheticMedia.makeVideo(seconds: 8)
        defer { try? FileManager.default.removeItem(at: video) }
        let s = newStory(); s.editorialMode = "highlights"
        let m = try realLocalMoment(s, video: video, tag: "explore")
        let parent = GeneratedOutputModel(title: "p", durationSeconds: 8, momentIds: [m.id],
                                          editorialTypeRaw: EditorialType.highlights.rawValue)
        parent.story = s; ctx.insert(parent); s.generatedOutputs.append(parent); try ctx.save()
        var seen: [EvidenceVideoType] = []
        let plan = validPlan([m])
        let coord = StoryCreationCoordinator(
            planner: FakePlanner(behavior: .ok(plan)), renderer: FakeRenderer(.ok(okResult())),
            context: ctx, jobClient: FakeJobClient(.ok(plan)),
            evidenceFetch: { ref in seen.append(ref.guidance.videoType); return nil },
            sourceRestore: { _ in ([:], []) })
        coord.createAnotherVersion(for: s, from: parent, requestedEditorialType: .fullStory)
        await awaitSettled(coord)
        XCTAssertEqual(seen, [.fullStory], "Highlights -> Full Story Explore must select frames for Full Story")
    }

    /// Rich AU v2 (editorial candidates incl. an UNTRUSTED model `evidence` string, timestamped events, the
    /// server-minted sampled_frame_ms) persisted as a MomentUnderstanding, exactly as the app stores it.
    private func completeRichAU(_ moment: MomentModel) {
        let json = """
        {"moment_id":"\(moment.id.uuidString)","schema_version":"moment_understanding/2",
         "sampled_frame_ms":[0,1000,2000,3000,4000,5000,6000,7000],
         "editorial":{"visual_candidates":[{"start_time":1.0,"end_time":3.0,"peak_time":2.0,"confidence":0.9,
                                            "evidence":"UNTRUSTED model-invented timing text"}],
                      "narrative_candidates":[{"start_time":0.0,"end_time":6.0,"confidence":0.7}]},
         "observed":{"summary":"a moment","subjects":[],"temporal_order_note":"",
                     "events":[{"start_time":1.5,"description":"reveal"}],
                     "useful_segments":[{"start_time":0,"end_time":5,"why_useful":"x"}]}}
        """
        ctx.insert(MomentUnderstandingModel(
            momentId: moment.id, schemaVersion: "moment_understanding/2",
            framePolicy: "p", promptVersion: "au/3", modelId: "x", nFrames: 24, understandingJSON: json))
    }

    // §7: through the REAL request-building path (SwiftData -> EditPlanRequestBuilder -> coordinator -> job client),
    // not a DTO unit test: v5.3 must carry request-level editorial_type and, per Moment (local AND cloud-only),
    // the editorial candidates, events and sampled_frame_ms, with the untrusted `evidence` string stripped.
    func test_p1f_v53Request_carriesEditorialTypeAndRichAUFields_forLocalAndCloudOnlyMoments() async throws {
        let video = try await SyntheticMedia.makeVideo(seconds: 8)
        defer { try? FileManager.default.removeItem(at: video) }
        let s = newStory()
        let local = try realLocalMoment(s, video: video, tag: "v53")
        let cloud = cloudOnlyMoment(s, tag: "v53")
        for m in [local, cloud] {   // replace the plain AU with rich AU v2
            let id = m.id
            if let old = try ctx.fetch(FetchDescriptor<MomentUnderstandingModel>(predicate: #Predicate { $0.momentId == id })).first {
                ctx.delete(old)
            }
            completeRichAU(m)
        }
        try ctx.save()
        let plan = validPlan([local])
        let fake = FakeJobClient(.ok(plan))
        let coord = StoryCreationCoordinator(
            planner: FakePlanner(behavior: .ok(plan)), renderer: FakeRenderer(.ok(okResult())),
            context: ctx, jobClient: fake,
            evidenceFetch: { _ in nil }, sourceRestore: { ids in ([:], ids) })
        coord.create(for: s)
        await awaitSettled(coord)

        let req = try XCTUnwrap(fake.lastRequest)
        XCTAssertEqual(req.editorialType, EditorialType.highlights.rawValue, "request-level editorial_type")
        XCTAssertEqual(req.moments.count, 2, "both the local and the cloud-only Moment are sent")
        for mo in req.moments {
            guard case let .object(o) = mo else { return XCTFail("moment is not an object") }
            XCTAssertNotNil(o["id"]); XCTAssertNotNil(o["duration_seconds"])
            XCTAssertNotNil(o["useful_segments"]); XCTAssertNotNil(o["summary"])
            guard case let .array(stamps)? = o["sampled_frame_ms"] else { return XCTFail("sampled_frame_ms missing") }
            XCTAssertEqual(stamps.count, 8)
            guard case let .array(events)? = o["events"] else { return XCTFail("events missing") }
            XCTAssertEqual(events.count, 1)
            guard case let .object(ed)? = o["editorial"],
                  case let .array(vcs)? = ed["visual_candidates"],
                  case let .object(vc)? = vcs.first else { return XCTFail("editorial.visual_candidates missing") }
            XCTAssertEqual(vc["peak_time"], .number(2.0))
            XCTAssertNil(vc["evidence"], "the untrusted model evidence string must not reach the planner")
            XCTAssertNotNil(ed["narrative_candidates"])
        }
    }
}

// MARK: - Killed DURING PREPARATION (dev 2026-11-13): the attempt is recorded at create start and resumes

extension StoryCreationCoordinatorTests {

    /// The attempt is durably recorded as "preparing" — with its operation id, type and editorial type — BEFORE
    /// anything is submitted, so a kill during on-device preparation leaves something to resume.
    func test_preparing_attemptIsRecordedBeforeSubmit() async throws {
        let s = newStory()
        let m1 = momentWithFile(s, rel: "media/prep-rec-1.mov", dur: 8); completeAU(m1, useful: [(0, 5)])
        let plan = validPlan([m1])
        let jobClient = FakeJobClient(.ok(plan))
        var seenAtSubmit: (phase: String, opId: String, type: String, editorial: String?)?
        jobClient.onSubmit = { [unowned self] in
            let sid = s.id
            let rows = (try? self.ctx.fetch(FetchDescriptor<PendingOperationModel>(
                predicate: #Predicate { $0.storyId == sid }))) ?? []
            if let r = rows.first { seenAtSubmit = (r.phase, r.operationId, r.operationType, r.editorialTypeRaw) }
        }
        let coord = StoryCreationCoordinator(planner: FakePlanner(behavior: .ok(plan)),
                                             renderer: FakeRenderer(.ok(okResult())), context: ctx,
                                             jobClient: jobClient)
        coord.create(for: s)
        await awaitSettled(coord)
        guard case .completed = coord.state else { return XCTFail("expected .completed, got \(coord.state)") }
        let seen = try XCTUnwrap(seenAtSubmit, "a pending row must already exist when the job is submitted")
        XCTAssertEqual(seen.phase, "preparing")
        XCTAssertEqual(seen.opId, jobClient.lastOperationId, "the recorded id is the one the server receives")
        XCTAssertEqual(seen.type, "original")
        XCTAssertNotNil(seen.editorial, "the attempt's editorial type is recorded up front")
        XCTAssertFalse(coord.hasRecoverablePendingOperation(storyId: s.id), "a saved create leaves nothing behind")
    }

    /// A failure BEFORE submit (nothing sent) must not leave a resumable row, or every foreground would re-run
    /// a failing attempt.
    func test_preparing_failureBeforeSubmitLeavesNothingToResume() async throws {
        let s = newStory()   // no Moments -> the request cannot be built (missing prerequisite)
        let jobClient = FakeJobClient(.failUnavailable)
        let coord = StoryCreationCoordinator(planner: FakePlanner(behavior: .fail(.unavailable)),
                                             renderer: FakeRenderer(.ok(okResult())), context: ctx,
                                             jobClient: jobClient)
        coord.create(for: s)
        await awaitSettled(coord)
        guard case .failed = coord.state else { return XCTFail("expected .failed, got \(coord.state)") }
        XCTAssertEqual(jobClient.submitCount, 0)
        XCTAssertFalse(coord.hasRecoverablePendingOperation(storyId: s.id))
        let sid = s.id
        let rows = try ctx.fetch(FetchDescriptor<PendingOperationModel>(predicate: #Predicate { $0.storyId == sid }))
        XCTAssertTrue(rows.isEmpty, "the preparing row of a failed pre-submit attempt is removed")
    }

    /// Reopen after a kill during preparation: the attempt is resumable, re-runs from preparation and submits
    /// exactly ONCE with the SAME operation id (server idempotency => never a duplicate inference).
    func test_preparing_resumeReRunsAndSubmitsOnceWithSameOperationId() async throws {
        let s = newStory()
        let m1 = momentWithFile(s, rel: "media/prep-res-1.mov", dur: 8); completeAU(m1, useful: [(0, 5)])
        let plan = validPlan([m1])
        let opId = "op-prep-\(UUID().uuidString)"
        let row = PendingOperationModel(storyId: s.id, operationId: opId, jobId: nil, operationType: "original",
                                        editorialTypeRaw: "full_story", phase: "preparing", outputFormat: "vertical")
        ctx.insert(row); s.planOperationId = opId; try ctx.save()
        let jobClient = FakeJobClient(.ok(plan))
        let coord = StoryCreationCoordinator(planner: FakePlanner(behavior: .ok(plan)),
                                             renderer: FakeRenderer(.ok(okResult())), context: ctx,
                                             jobClient: jobClient)
        XCTAssertTrue(coord.hasRecoverablePendingOperation(storyId: s.id), "a recent preparing attempt is resumable")
        XCTAssertTrue(coord.resumePendingOperation(for: s))
        await awaitSettled(coord)
        guard case .completed(let out) = coord.state else { return XCTFail("expected .completed, got \(coord.state)") }
        XCTAssertEqual(jobClient.submitCount, 1, "exactly one submit")
        XCTAssertEqual(jobClient.lastOperationId, opId, "resubmits under the ORIGINAL operation id")
        XCTAssertEqual(jobClient.lastRequest?.editorialType, "full_story", "keeps the attempt's recorded editorial type")
        XCTAssertEqual(out.operationType, "original")
        XCTAssertEqual(s.generatedOutputs.count, 1, "exactly one version")
        XCTAssertFalse(coord.hasRecoverablePendingOperation(storyId: s.id))
    }

    /// A pre-submit REVISE resumes with its exact instructions (they exist nowhere else before submit).
    func test_preparing_reviseResumeUsesStoredRevisionContext() async throws {
        let s = newStory()
        let m1 = momentWithFile(s, rel: "media/prep-rev-1.mov", dur: 8); completeAU(m1, useful: [(0, 5)])
        let plan = validPlan([m1])
        let c0 = StoryCreationCoordinator(planner: FakePlanner(behavior: .ok(plan)),
                                          renderer: FakeRenderer(.ok(okResult())), context: ctx,
                                          jobClient: FakeJobClient(.ok(plan)))
        c0.create(for: s); await awaitSettled(c0)
        guard case .completed(let base) = c0.state else { return XCTFail("base create failed") }

        let rc = RevisionContextBuilder.revise(base: base, directives: ResolvedDirectives(),
                                               softDirection: "make the ending slower")
        let rcJSON = String(data: try JSONEncoder().encode(rc), encoding: .utf8)
        let opId = "op-prep-rev-\(UUID().uuidString)"
        let row = PendingOperationModel(storyId: s.id, operationId: opId, jobId: nil, operationType: "revision",
                                        baseVersionId: (base.versionId ?? base.id).uuidString,
                                        phase: "preparing", outputFormat: "vertical")
        row.revisionContextJSON = rcJSON
        ctx.insert(row); s.planOperationId = opId; s.planJobId = nil; try ctx.save()

        let jobClient = FakeJobClient(.ok(plan))
        let coord = StoryCreationCoordinator(planner: FakePlanner(behavior: .ok(plan)),
                                             renderer: FakeRenderer(.ok(okResult())), context: ctx,
                                             jobClient: jobClient)
        XCTAssertTrue(coord.resumePendingOperation(for: s))
        await awaitSettled(coord)
        guard case .completed(let out) = coord.state else { return XCTFail("expected .completed, got \(coord.state)") }
        let sent = try XCTUnwrap(jobClient.lastRequest?.revisionContext, "a revise must carry its context")
        guard case .object(let o) = sent else { return XCTFail("revision_context is not an object") }
        XCTAssertEqual(o["mode"], .string("revise"))
        XCTAssertEqual(o["soft_direction"], .string("make the ending slower"), "the user's instruction survived the kill")
        XCTAssertEqual(out.operationType, "revision")
        XCTAssertEqual(jobClient.submitCount, 1)
    }

    /// Resuming submits paid AI, so a preparing attempt older than the window is discarded, never resumed.
    func test_preparing_expiredAttemptIsDiscardedNotResumed() async throws {
        let s = newStory()
        let opId = "op-prep-old-\(UUID().uuidString)"
        let old = Date().addingTimeInterval(-(StoryCreationCoordinator.preparingResumeWindow + 60))
        let row = PendingOperationModel(storyId: s.id, operationId: opId, jobId: nil, operationType: "original",
                                        phase: "preparing", outputFormat: "vertical", createdAt: old, updatedAt: old)
        ctx.insert(row); try ctx.save()
        let jobClient = FakeJobClient(.failUnavailable)
        let coord = StoryCreationCoordinator(planner: FakePlanner(behavior: .fail(.unavailable)),
                                             renderer: FakeRenderer(.ok(okResult())), context: ctx,
                                             jobClient: jobClient)
        XCTAssertFalse(coord.hasRecoverablePendingOperation(storyId: s.id))
        XCTAssertFalse(coord.resumePendingOperation(for: s))
        XCTAssertEqual(jobClient.submitCount, 0, "nothing is submitted for an expired attempt")
        let sid = s.id
        XCTAssertTrue(try ctx.fetch(FetchDescriptor<PendingOperationModel>(
            predicate: #Predicate { $0.storyId == sid })).isEmpty, "the expired row is removed")
    }

    /// The shared resumability rule, pinned (coordinator, app recovery and the Result banner all use it).
    func test_preparing_isResumableRule() {
        let now = Date()
        func row(_ phase: String, job: String? = nil, age: TimeInterval = 0) -> PendingOperationModel {
            PendingOperationModel(storyId: UUID(), operationId: "op-rule-\(UUID().uuidString)", jobId: job,
                                  operationType: "original", phase: phase,
                                  createdAt: now.addingTimeInterval(-age), updatedAt: now.addingTimeInterval(-age))
        }
        XCTAssertTrue(StoryCreationCoordinator.isResumable(row("preparing"), now: now))
        XCTAssertFalse(StoryCreationCoordinator.isResumable(
            row("preparing", age: StoryCreationCoordinator.preparingResumeWindow + 1), now: now))
        XCTAssertTrue(StoryCreationCoordinator.isResumable(row("planning", job: "j"), now: now), "unchanged: a job resumes")
        XCTAssertFalse(StoryCreationCoordinator.isResumable(row("submitting"), now: now), "unchanged: no job, no bytes")
        XCTAssertFalse(StoryCreationCoordinator.isResumable(row("abandoned"), now: now))
    }

    // MARK: - Billing V2: a definitive submit refusal ends the operation (dev 2026-11-21, job 2e057035)

    func test_billing402AtSubmit_endsTheOperation_noResumableRow_noLingeringBanner() async throws {
        let s = newStory()
        let m1 = momentWithFile(s, rel: "media/bill-402-1.mov", dur: 8); completeAU(m1, useful: [(0, 5)])
        let jobClient = FakeJobClient(.refuse402)
        let renderer = FakeRenderer(.ok(okResult()))
        let coord = StoryCreationCoordinator(planner: FakePlanner(behavior: .ok(validPlan([m1]))),
                                             renderer: renderer, context: ctx, jobClient: jobClient)
        coord.create(for: s)
        await awaitSettled(coord)
        guard case .entitlementDenied(let d)? = coord.lastFailure else {
            return XCTFail("expected entitlementDenied, got \(String(describing: coord.lastFailure))")
        }
        XCTAssertEqual(d.code, .videoCreditsExhausted)
        XCTAssertFalse(renderer.called)
        XCTAssertFalse(coord.hasRecoverablePendingOperation(storyId: s.id),
                       "a refused attempt must not stay resumable (that kept 'Creating…' on screen forever)")
        XCTAssertNil(s.planJobId); XCTAssertNil(s.planOperationId, "the next attempt mints a NEW operation")
        let sid = s.id
        let rows = try ctx.fetch(FetchDescriptor<PendingOperationModel>(predicate: #Predicate { $0.storyId == sid }))
        XCTAssertTrue(rows.allSatisfy { !$0.isRecoverable })
        XCTAssertEqual(rows.first?.failureCategory, StoryCreationCoordinator.refusedCategoryBilling)
        XCTAssertTrue(rows.allSatisfy { !PendingJobSubmitStore.exists(operationId: $0.operationId) }, "cached bytes dropped")
    }

    func test_quota429AtSubmit_endsTheOperation() async throws {
        let s = newStory()
        let m1 = momentWithFile(s, rel: "media/bill-429-1.mov", dur: 8); completeAU(m1, useful: [(0, 5)])
        let coord = StoryCreationCoordinator(planner: FakePlanner(behavior: .ok(validPlan([m1]))),
                                             renderer: FakeRenderer(.ok(okResult())), context: ctx,
                                             jobClient: FakeJobClient(.refuse429))
        coord.create(for: s)
        await awaitSettled(coord)
        guard case .quotaDenied? = coord.lastFailure else { return XCTFail("expected quotaDenied") }
        XCTAssertFalse(coord.hasRecoverablePendingOperation(storyId: s.id))
    }

    func test_lostReplyResend_refused402_endsTheRow_insteadOfRetryingForever() async throws {
        let s = newStory()
        let opId = "op-refused-\(UUID().uuidString)"
        let op = PendingOperationModel(storyId: s.id, operationId: opId, jobId: nil,
                                       operationType: "another_version", phase: "submitting", outputFormat: "vertical")
        ctx.insert(op); try ctx.save()
        s.planOperationId = opId; try ctx.save()
        PendingJobSubmitStore.save(PreparedJobSubmit(body: Data("multipart".utf8), boundary: "b"), operationId: opId)
        defer { PendingJobSubmitStore.remove(operationId: opId) }
        let jobClient = FakeJobClient(.refuse402)
        let coord = StoryCreationCoordinator(planner: FakePlanner(behavior: .ok(validPlan([]))),
                                             renderer: FakeRenderer(.ok(okResult())), context: ctx, jobClient: jobClient)
        XCTAssertTrue(coord.resumePendingOperation(for: s))
        await awaitSettled(coord)
        XCTAssertEqual(jobClient.submitPreparedCount, 1, "a definitive refusal is not retried")
        guard case .entitlementDenied? = coord.lastFailure else { return XCTFail("expected entitlementDenied") }
        XCTAssertFalse(coord.hasRecoverablePendingOperation(storyId: s.id))
        XCTAssertFalse(PendingJobSubmitStore.exists(operationId: opId))
        XCTAssertEqual(op.failureCategory, StoryCreationCoordinator.refusedCategoryBilling)
    }

    func test_lostReplyResend_adoptsTheRefusedJob_showsUpgrade_notGenericRetry() async throws {
        let s = newStory()
        let m1 = momentWithFile(s, rel: "media/bill-adopt-1.mov", dur: 8); completeAU(m1, useful: [(0, 5)])
        let opId = "op-adopt-\(UUID().uuidString)"
        let op = PendingOperationModel(storyId: s.id, operationId: opId, jobId: nil,
                                       operationType: "another_version", phase: "submitting", outputFormat: "vertical")
        ctx.insert(op); try ctx.save()
        s.planOperationId = opId; try ctx.save()
        PendingJobSubmitStore.save(PreparedJobSubmit(body: Data("multipart".utf8), boundary: "b"), operationId: opId)
        defer { PendingJobSubmitStore.remove(operationId: opId) }
        let coord = StoryCreationCoordinator(planner: FakePlanner(behavior: .ok(validPlan([m1]))),
                                             renderer: FakeRenderer(.ok(okResult())), context: ctx,
                                             jobClient: FakeJobClient(.adoptRefusedJob))
        XCTAssertTrue(coord.resumePendingOperation(for: s))
        await awaitSettled(coord)
        guard case .entitlementDenied? = coord.lastFailure else {
            return XCTFail("expected entitlementDenied, got \(String(describing: coord.lastFailure))")
        }
        XCTAssertFalse(coord.hasRecoverablePendingOperation(storyId: s.id))
    }
}
