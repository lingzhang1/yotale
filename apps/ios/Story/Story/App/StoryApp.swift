import SwiftUI
import SwiftData

// App entry. Owns the SwiftData ModelContainer and injects it into the
// view hierarchy. On first launch, ensures the media directory and an
// opaque LocalIdentity exist (spec 03 §9 — no account required).

@main
struct StoryApp: App {
    let container: ModelContainer
    // P0 Beta Auth Increment 4: the shared session layer. Restored on launch; adopts anonymous local content
    // on first sign-in. Views read it from the environment; the networking seam gets its token via AuthStore.
    @State private var auth = AuthStore()
    @State private var billing = BillingStore()   // Billing V1 / B3: server-authoritative entitlement + StoreKit purchase flow
    // App language (English | 简体中文 | follow iPhone). One store, injected below; see AppLanguage.swift.
    @State private var languageStore = AppLanguageStore.shared

    init() {
        // Account deletion (design 5.7): if a deletion was accepted, wipe local data NOW, before any ModelContainer
        // exists, so no file of an open store is ever deleted. On failure the marker stays and the app runs on an
        // in-memory store behind the deletion lock screen (nothing touches disk until a retry succeeds).
        let wipe = LocalWipe.runIfPending()
        if wipe != .nothingPending { print("ACCOUNT_DELETION local wipe: \(wipe)") }
        // Backend selection: the build's xcconfig decides (Story = dev, Story (Beta) = beta). Delete backend
        // values older builds persisted (they made a Debug build stick to a past scheme's backend), then log ONE
        // line with what this launch ACTUALLY uses. Runs before any StoryAuthConfig / StoryBackend value is read.
        let cleared = StoryLaunchConfig.clearLegacyOverrides()
        if cleared > 0 { print("STORY_ENVIRONMENT cleared \(cleared) legacy saved backend values") }
        print(StoryEnvironment.launchSummary())
        let schema = Schema([
            StoryModel.self, MomentModel.self, StoryMomentLink.self,
            AssetModel.self, GeneratedOutputModel.self,
            LocalIdentityModel.self,
            MomentUnderstandingModel.self, AssetUnderstandingJobModel.self,
            StoryCoverageModel.self, StoryGuideModel.self,
            StoryScenePinModel.self,   // Guide v2.1: user-pinned shooting-script scenes (refinement-protected)
            StoryMusicDirectionModel.self,
            MyMusicAssetModel.self,
            PendingOperationModel.self,
            MusicPlanCacheModel.self,
            DurationRecCacheModel.self,
            MediaUploadJobModel.self,  // R4-A: persistent cloud-upload queue
            AutoBackupSettingModel.self,   // R4-A.1: account-scoped Auto Backup preference
            MediaDownloadJobModel.self,   // R6: persistent cloud-download/restore state
            OptimizationSettingModel.self,   // R5: account-scoped Optimize-iPhone-Storage preference
            StorySyncJobModel.self,   // R7-C: persistent Story sync state (dirty/revision/conflict)
            GeneratedOutputBackupJobModel.self   // R7-D: persistent generated-MP4 backup queue state
        ])
        let storeURL = URL.applicationSupportDirectory.appending(path: "default.store")
        if case .failed = wipe {
            // swiftlint:disable:next force_try
            container = try! ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        } else {
        do {
            // Default store location (unchanged) so existing on-device Stories keep loading.
            container = try ModelContainer(for: schema)
        } catch {
            // NON-DESTRUCTIVE migration failure (owner rule: never delete user data to recover). A schema
            // change can make an OLD on-device store fail migration — but we must NOT delete .store/-shm/-wal,
            // because that silently discards the user's Stories, Moments and rendered videos. Instead we keep
            // the existing store intact (so a FIXED build can retry the migration) and surface the failure
            // loudly. We boot a SEPARATE, clearly-named fallback store so the app is usable (not bricked) while
            // the real store is preserved for recovery; nothing is written back over the user's data.
            MediaEngineV1.beacon("ModelContainer migration FAILED (store PRESERVED, NOT deleted): \(String(describing: error).prefix(200))")
            let preservedPath = storeURL.path
            MediaEngineV1.beacon("Preserved store remains at \(preservedPath) — install a fixed build to retry migration; no user data was removed.")
            do {
                // A distinct recovery store — never the user's default.store — so the original is untouched.
                let fallbackURL = URL.applicationSupportDirectory.appending(path: "recovery-fallback.store")
                let config = ModelConfiguration(url: fallbackURL)
                container = try ModelContainer(for: schema, configurations: config)
            } catch {
                // Even the clean fallback store could not be created — genuinely unrecoverable, but the user's
                // original default.store is STILL on disk and intact for a future fixed build.
                fatalError("Failed to create fallback ModelContainer (original store preserved at \(preservedPath)): \(error)")
            }
        }
        }
        AccountDeletionCoordinator.shared.bootstrap(wipe: wipe)
        MediaStore.shared.ensureMediaDirectory()
        MediaStore.shared.purgeDownloadTemps()   // R6: discard partial downloads from a prior run (whole-file retry)
        RenderOutputStore.shared.purgeDownloadTemps()   // R7-D: discard partial generated-MP4 restores (whole-file retry)
        MediaResolver.shared.recoverInterruptedRestores(context: container.mainContext)   // R5: unstick restoring assets
        Self.ensureLocalIdentity(container.mainContext)
        // Milestone D §6-7: recover orphaned RUNNING AU jobs (app killed mid-run) to
        // PENDING, then drain opportunistically. Non-blocking.
        let auQueue = AssetUnderstandingQueue(context: container.mainContext)
        auQueue.recoverOrphans()
        Task { await auQueue.drain() }
        // P0 Phase 2 + R1: edit-plan operation recovery is now ACCOUNT-SCOPED and runs AFTER sign-in (in the
        // auth.state onChange) and on foreground — not here at container init, where no account is resolved yet
        // (a nil-account recovery is a no-op by design, and must never resume another account's render).
    }

    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            AccountDeletionRootView { HomeView() }
                // Rebuild the view tree when the EFFECTIVE app language changes so String-valued text computed in
                // view bodies (L10n.t) refreshes too. Stories, Moments and GeneratedOutputs live in SwiftData and
                // are untouched; only navigation state resets to Home.
                .id(languageStore.effective)
                .environment(\.locale, languageStore.locale)
                .environment(languageStore)
                .environment(auth)
                .environment(billing)
                .task {
                    billing.start()   // StoreKit transaction listener + product load; no entitlement is decided on the device
                    // Gate paid Asset Understanding on an authenticated session (Phase 4): the AU queue drains
                    // only when this returns true. In dev optional-auth a restored/real session reports true;
                    // signed out, AU jobs stay PENDING and resume on sign-in (no model call meanwhile).
                    AssetUnderstandingQueue.sharedIsAuthed = { [weak auth] in auth?.isSignedIn ?? false }
                    // AU background continuity: refresh the token BEFORE each paid request (the captured
                    // authTokenProvider snapshot goes stale while backgrounded), know the live network path, and
                    // resume the queue when the network returns.
                    AssetUnderstandingQueue.sharedEnsureFreshToken = { [weak auth] in
                        guard let auth else { return false }
                        return await auth.validAccessToken() != nil
                    }
                    AssetUnderstandingQueue.sharedIsOnline = { NetworkReachability.shared.isSatisfied }
                    AUDiag.printAtLaunch()   // the previous run's AU/background-task events, incl. how it ended
                    AUDiag.record("launch app=\(AssetUnderstandingQueue.backgroundState())")
                    // A purchase lifts the Free starter's Moment limit: run the analysis it had refused now.
                    BillingStore.onBecameUnlimited = {
                        let q = AssetUnderstandingQueue(context: container.mainContext)
                        if q.resumeBillingParked() > 0 { Task { await q.drain() } }
                    }
                    NetworkReachability.shared.onBecameSatisfied = {
                        let q = AssetUnderstandingQueue(context: container.mainContext)
                        Task { await q.drain() }
                    }
                    // AI Ideas held background uploads while the user waited; resume all three queues now.
                    InteractiveAIHold.onRelease = {
                        let q = AssetUnderstandingQueue(context: container.mainContext)
                        Task { await q.drain() }
                        let uq = makeUploadQueue()
                        Task { await uq.drain() }
                        let obq = makeOutputBackupQueue()
                        Task { await obq.drain() }
                    }
                    // P1-E (AU durability): push a completed understanding to the account store as soon as it
                    // is produced (AU drain) OR as soon as its media becomes cloud-backed (upload verified),
                    // instead of only on the next foreground/sign-in. Bound here to the live AuthStore +
                    // container context; the push is idempotent (PUT) and already skips understandings whose
                    // media is not yet cloud-backed, so firing it on both edges never loses or duplicates data.
                    let pushUnderstanding: () -> Void = { [weak auth] in
                        let ctx = container.mainContext
                        let owner = auth?.storyUserId
                        Task { await UnderstandingSync.shared.push(
                            context: ctx, activeOwner: owner,
                            token: { [weak auth] in await auth?.validAccessToken() }) }
                    }
                    AssetUnderstandingQueue.sharedPushUnderstanding = pushUnderstanding
                    MediaUploadQueue.sharedPushUnderstanding = pushUnderstanding
                    // R4-A.1 — the capture/import sites call this after persisting a new Moment; it auto-enrolls
                    // + drains ONLY when the active account has Auto Backup ON (no-op otherwise). Bound here to
                    // the live AuthStore so capture code needn't hold it.
                    MediaUploadQueue.sharedAutoEnroll = { moment in
                        let q = makeUploadQueue()
                        if q.autoEnrollIfEnabled(moment: moment) != nil {
                            Task { await q.drain() }
                        }
                    }
                    // R7-D — the render-completion site calls this after persisting a new GeneratedOutput; it
                    // auto-enrolls the rendered MP4 for VERIFIED cloud backup + drains ONLY when the active
                    // account has Auto Backup ON (no-op otherwise). Reuses the R4 multipart pipeline.
                    GeneratedOutputBackupQueue.sharedAutoEnroll = { output in
                        let q = makeOutputBackupQueue()
                        if q.autoEnrollIfEnabled(output: output) != nil {
                            Task { await q.drain() }
                        }
                    }
                    // Restore a prior session (silent refresh if the access token expired) and install the
                    // first-sign-in ADOPTION hook: stamp the resolved account onto the device's LocalIdentity
                    // so existing anonymous Stories/Moments are adopted with ZERO data movement. Never deletes
                    // SwiftData; never reassigns content already owned by a DIFFERENT account.
                    // R1 — on first sign-in, run the DEV-ONLY designated-account backfill (owner Decision 3):
                    // stamp pre-R1 nil-owner Stories (and their outputs) to the designated account IFF that
                    // account is the one signing in. Idempotent, non-destructive, never overwrites an explicit
                    // owner, DEBUG-only, and never touches local-only Moments (they stay shared). New Stories are
                    // already stamped at creation; this only migrates legacy pre-ownership Stories.
                    auth.onFirstSignInAdopt = { canonicalId, legacySub in
                        let ctx = container.mainContext
                        // Keep the device LocalIdentity stamp for provenance (first canonical account seen).
                        if let ident = (try? ctx.fetch(FetchDescriptor<LocalIdentityModel>()))?.first,
                           ident.accountId == nil {
                            ident.accountId = canonicalId
                            ident.linkedAt = .now
                            try? ctx.save()
                        }
                        // R1.1 — FIRST re-key this account's R1 Stories from the legacy Cognito sub to the
                        // canonical id (so sub-stamped Stories stay visible under the canonical identity). Only
                        // this account's own sub-owned rows are touched.
                        let rekeyed = DevOwnershipBackfill.rekeySubToCanonical(
                            legacySub: legacySub, canonicalId: canonicalId, context: ctx)
                        if rekeyed > 0 {
                            MediaEngineV1.beacon("R1.1 re-key: sub->canonical for \(rekeyed) Stories")
                        }
                        // THEN the dev-only designated-account backfill for any pre-R1 nil-owner Stories,
                        // recognising the designated account by its sub but stamping the canonical id.
                        let stamped = DevOwnershipBackfill.runIfDesignatedAccount(
                            signedInSub: legacySub, canonicalId: canonicalId, context: ctx)
                        if stamped > 0 {
                            MediaEngineV1.beacon("R1 dev backfill: stamped \(stamped) pre-R1 Stories to designated account (canonical id)")
                        }
                    }
                    await auth.restore()
                }
                .onChange(of: auth.state) { _, newState in
                    // On sign-in, resume any deferred background AU (Phase 4): jobs enqueued while signed out
                    // are still PENDING; the existing idempotent upsert + orphan recovery process each exactly
                    // once under the now-authenticated account — never a duplicate understanding row.
                    if newState != .signedIn { billing.reset() }   // R2: account-bound billing state never outlives the session
                    if newState == .signedIn {
                        // Billing V1 / B3 + V2: read the server's entitlement for this account, and re-post any Plus purchase whose
                        // earlier post failed (401 / offline) so a paying user is never left on Subscribe.
                        Task { await billing.recoverPendingTransactions() }
                        let q = AssetUnderstandingQueue(context: container.mainContext)
                        Task { await q.drain() }
                        // R1: edit-plan recovery is account-scoped and runs on sign-in — resumes ONLY the
                        // now-authenticated account's unfinished operations (never another account's).
                        PendingOperationRecovery(context: container.mainContext,
                                                 activeAccountId: auth.storyUserId).recoverAll()
                        // R4-A: recover orphaned uploads + drain this account's upload queue. Account-scoped —
                        // drains ONLY the now-active account's jobs; A's jobs stay PENDING until A is active.
                        let uq = makeUploadQueue()
                        uq.recoverOrphans()
                        Task { await uq.drain() }
                        // R7-D: recover orphaned generated-MP4 backups + drain this account's output-backup
                        // queue (account-scoped, same discipline as the originals queue).
                        let obq = makeOutputBackupQueue()
                        obq.recoverOrphans()
                        Task { await obq.drain() }
                        // R6: reconcile local Moment cloud-state from the SERVER (/v1/media). Restores the
                        // "backed up" truth (badges + on-demand restore eligibility) after a store migration,
                        // reinstall, or on a new device — the server is authoritative about what is verified.
                        // Best-effort, non-blocking, idempotent; never clears a stamp, never downloads bytes.
                        let ctx = container.mainContext
                        let owner = auth.storyUserId
                        Task { await MediaResolver.shared.reconcileCloudState(
                            context: ctx, activeOwner: owner,
                            token: { [weak auth] in await auth?.validAccessToken() }) }
                        // R7-C: pull account-owned Story docs (clean-apply, dirty preserved, cloud-only shells)
                        // then push local dirt — SERIALIZED (pull before push) on one context to avoid the
                        // concurrent-Task race that dropped a new story's adopt on Device B.
                        Task { await StorySyncCoordinator.shared.reconcile(
                            context: ctx, activeOwner: owner,
                            token: { [weak auth] in await auth?.validAccessToken() }) }
                        Task { await UnderstandingSync.shared.push(
                            context: ctx, activeOwner: owner,
                            token: { [weak auth] in await auth?.validAccessToken() }) }
                        // P1-E — restore account-owned My Music: imported-audio bytes (download+verify) and
                        // saved catalog-track references. Loss-safe (empty remote never clears local); idempotent.
                        Task { await MyMusicCloudBackup.restore(
                            context: ctx, owner: owner ?? "",
                            accessToken: (await auth.validAccessToken()) ?? "") }
                        Task { await MyMusicFavoritesSync.shared.reconcile(
                            context: ctx, activeOwner: owner,
                            token: { [weak auth] in await auth?.validAccessToken() }) }
                    }
                }
        }
        .modelContainer(container)
        .onChange(of: scenePhase) { _, phase in
            // Opportunistic AU drain when the app becomes active (network may now be up,
            // or pending jobs may have been enqueued last session).
            if phase == .active {
                AssetUnderstandingQueue.stopGate.clear()   // a prior system expiration only paused the drain
                let q = AssetUnderstandingQueue(context: container.mainContext)
                Task { await q.drain() }
                // P0 Phase 2 + R1: on every foreground, resume any unfinished edit-plan operation whose poll was
                // suspended while backgrounded (or whose job completed while we were away). ACCOUNT-SCOPED
                // (only the signed-in account's Stories), idempotent + single-flight.
                PendingOperationRecovery(context: container.mainContext,
                                         activeAccountId: auth.storyUserId).recoverAll()
                // R4-A: on foreground, recover + drain the active account's upload queue (network may be back).
                let uq = makeUploadQueue()
                uq.recoverOrphans()
                Task { await uq.drain() }
                // R7-D: on foreground, recover + drain the active account's generated-MP4 backup queue.
                let obq = makeOutputBackupQueue()
                obq.recoverOrphans()
                Task { await obq.drain() }
                // R6: reconcile cloud-state from the server on foreground too, so an ALREADY-signed-in relaunch
                // (the sign-in onChange does not fire) still restores backup badges after a store migration.
                if auth.isSignedIn {
                    Task { await billing.recoverPendingTransactions() }   // Billing V2: retry unfinished Plus transactions
                    let ctx = container.mainContext
                    let owner = auth.storyUserId
                    Task { await MediaResolver.shared.reconcileCloudState(
                        context: ctx, activeOwner: owner,
                        token: { [weak auth] in await auth?.validAccessToken() }) }
                    Task { await StorySyncCoordinator.shared.reconcile(
                        context: ctx, activeOwner: owner,
                        token: { [weak auth] in await auth?.validAccessToken() }) }
                    Task { await UnderstandingSync.shared.push(
                        context: ctx, activeOwner: owner,
                        token: { [weak auth] in await auth?.validAccessToken() }) }
                    // P1-E — on foreground, restore + reconcile My Music (imported bytes + saved references).
                    Task { await MyMusicCloudBackup.restore(
                        context: ctx, owner: owner ?? "",
                        accessToken: (await auth.validAccessToken()) ?? "") }
                    Task { await MyMusicFavoritesSync.shared.reconcile(
                        context: ctx, activeOwner: owner,
                        token: { [weak auth] in await auth?.validAccessToken() }) }
                }
            }
        }
    }

    /// R4-A — build a MediaUploadQueue bound to the live AuthStore. The token closure returns a VALID token
    /// ONLY for the currently-active account (rule 9: never B's token for A's job); for any other owner it
    /// returns nil, so that owner's jobs are simply deferred until that account is active again.
    @MainActor
    private func makeUploadQueue() -> MediaUploadQueue {
        MediaUploadQueue(
            context: container.mainContext,
            activeOwner: { [weak auth] in auth?.storyUserId },
            tokenForOwner: { [weak auth] owner in
                guard let auth, auth.storyUserId == owner else { return nil }
                return await auth.validAccessToken()
            })
    }

    /// R7-D — build a GeneratedOutputBackupQueue bound to the live AuthStore. Same account-scoping as the
    /// originals queue: the token closure returns a VALID token ONLY for the currently-active account.
    @MainActor
    private func makeOutputBackupQueue() -> GeneratedOutputBackupQueue {
        GeneratedOutputBackupQueue(
            context: container.mainContext,
            activeOwner: { [weak auth] in auth?.storyUserId },
            tokenForOwner: { [weak auth] owner in
                guard let auth, auth.storyUserId == owner else { return nil }
                return await auth.validAccessToken()
            })
    }

    @MainActor
    static func ensureLocalIdentity(_ context: ModelContext) {
        let existing = try? context.fetch(FetchDescriptor<LocalIdentityModel>())
        if existing?.isEmpty ?? true {
            context.insert(LocalIdentityModel())
            try? context.save()
        }
    }
}
