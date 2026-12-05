import Foundation
import UIKit
import Observation
import SwiftData
import HealthKit
import AARCKit

/// iPhone-side sink for the watch's 1 Hz `LiveMetrics` stream. Holds the
/// latest snapshot, the current run identity, and a "is the watch
/// currently feeding us data" health indicator. SwiftUI views observe
/// this directly; in later phases the ScriptEngine will subscribe too.
@Observable
@MainActor
final class LiveMetricsConsumer {
    static let shared = LiveMetricsConsumer()

    /// Latest snapshot pushed by the watch. Resets to nil between runs.
    var latest: LiveMetrics?

    /// Run identity supplied by the watch's `workoutStarted` event.
    var currentRunId: UUID?
    var startedAt: Date?
    /// Race day: true while the watch session is live in the corral and the
    /// race clock has not started. Every engine stays quiet; the camera and
    /// the live channel are already running. Cleared by the gate press.
    private(set) var awaitingGate = false
    private(set) var gateCrossedAt: Date?
    /// Stashed by PhoneSession when it sees prepareWorkout (watch-initiated)
    /// or by RunOrchestrator when starting from the phone, so the Live
    /// Activity can label the run "Treadmill" / "Outdoor" correctly.
    /// Defaults to outdoor when unknown.
    var pendingRunType: RunType = .outdoor
    var pendingPersonalityId: String = "roast_coach"
    /// City resolved for the run in progress, captured at run-end (before
    /// PlaceContext tears down) and stamped onto the persisted RunRecord.
    private var pendingRunCity: String?

    /// HK workout UUID supplied by `workoutEnded`.
    var lastFinishedWorkoutUUID: UUID?

    /// When the most recent live-metrics packet arrived. Used by the
    /// connection watchdog to detect a stale watch link.
    var lastUpdateAt: Date?

    /// True iff a workout is in progress according to the watch.
    var isRunActive: Bool {
        guard let latest else { return false }
        return latest.state == .running || latest.state == .paused
    }

    /// True if no live metrics have arrived for >10s while supposedly
    /// active. The UI surfaces this as a "watch reconnecting…" hint.
    var isWatchStale: Bool {
        guard isRunActive, let lastUpdateAt else { return false }
        return Date().timeIntervalSince(lastUpdateAt) > 10
    }

    // MARK: - Frozen-stream detection (run C9F4129B take one)
    //
    // The watch can deliver a DEAD data stream that still ticks: packets keep
    // arriving, but HR is frozen to the exact same value and distance never
    // moves (field case: HR pinned at 97.0 for 3 straight minutes, zero
    // distance; the coach then roasted "stationary" on broken data). A live
    // human's HR never flatlines to the decimal, so identical-HR + no-distance
    // over a sustained window means the SENSOR STREAM is stalled, not the
    // runner. Surfaced as a banner ("Watch sensors stalled") and used by
    // ContextualCoach to suppress the stationary roast.
    private(set) var watchDataFrozen = false
    private var frozenProbeHR: Double?
    private var frozenProbeDistance: Double = 0
    private var frozenProbeSince: Date?
    /// Identical HR + <1m distance for this long ⇒ frozen. HK HR updates
    /// every ~5s with natural variation; 45s of bit-identical readings is
    /// implausible for a live stream.
    private let frozenAfterSeconds: TimeInterval = 45

    /// Internal (not private) so Harness B can drive it with synthetic clocks.
    func updateFrozenDetection(_ metrics: LiveMetrics, now: Date = .now) {
        guard metrics.state == .running, let hr = metrics.currentHeartRate, hr > 0 else {
            // No HR yet (warm-up) or paused/ended: no basis to judge.
            frozenProbeSince = nil
            watchDataFrozen = false
            return
        }
        let hrIdentical = frozenProbeHR == hr
        let distStuck = abs(metrics.distanceMeters - frozenProbeDistance) < 1
        if hrIdentical && distStuck {
            if frozenProbeSince == nil { frozenProbeSince = now }
            let stalled = now.timeIntervalSince(frozenProbeSince ?? now) >= frozenAfterSeconds
            if stalled && !watchDataFrozen {
                watchDataFrozen = true
                RunEventLog.shared.record(
                    "watch.dataFrozen",
                    "sensor stream stalled: HR pinned at \(hr), distance stuck at \(Int(metrics.distanceMeters))m",
                    data: ["hr": String(hr), "d": String(format: "%.1f", metrics.distanceMeters)])
            }
        } else {
            // Stream came alive (HR moved or distance advanced) — reset.
            if watchDataFrozen {
                RunEventLog.shared.record("watch.dataRecovered", "sensor stream resumed")
            }
            frozenProbeHR = hr
            frozenProbeDistance = metrics.distanceMeters
            frozenProbeSince = nil
            watchDataFrozen = false
        }
    }

    func ingest(_ metrics: LiveMetrics) {
        // PHANTOM-RUN DEFENSE (phone side). A mirrored `.metrics` packet flips
        // the phone into "running" directly — it never passes through
        // `ingestStarted`, so that guard can't see it. If metrics arrive with NO
        // run started here (currentRunId == nil) AND we couldn't start one
        // anyway (a summary is presenting / another run is active), this is a
        // zombie watch session re-mirroring an ended run. Refuse, kill the
        // ghost, and log it — the watch-side fix should prevent this ever firing,
        // so a hit here on the next run pinpoints a path we missed.
        // Only a SUMMARY on screen makes unkeyed metrics a phantom. The other
        // half of canStartNewRun (isRunActive) is set by the previous tick of
        // this very stream when it arrives before its identity (relaunch
        // mid-run), so testing it here ended the live watch run on the second
        // tick. Simulator pair, 2026-10-14; live in builds 198-200.
        if currentRunId == nil, RunSummaryStore.shared.isPresenting {
            RunEventLog.shared.record(
                "run.phantomMetrics",
                "mirrored metrics refused — no active run while a summary is presenting",
                data: ["state": String(describing: metrics.state)])
            MirroringReceiver.shared.endFromPhone()
            PhoneSession.shared.sendStateEvent(.endWorkout)
            return
        }
        // RELAUNCH MID-RUN (founder, 2026-10-14: "if this happens on race
        // day I need to relaunch and resume, the watch is still emitting").
        // Metrics are flowing, we know no run, and the crash breadcrumb says
        // which run this is: re-key every engine to it NOW, before the watch
        // has even answered the identity request. Same runId, same start
        // time, log appended, nothing replayed.
        if currentRunId == nil { resumedFromMarker = false }
        // A fresh unkeyed stream (relaunch, or a watch-started run whose
        // identity is still in flight) carries no gate state from before.
        if currentRunId == nil, latest == nil { awaitingGate = false; gateCrossedAt = nil }
        if currentRunId == nil, let m = UnfinishedRunStore.pending,
           Self.markerIsResumable(m, allowTest: RunOrchestrator.shared.testMode == .real) {
            pendingRunType = RunType(rawValue: m.runTypeRaw) ?? pendingRunType
            pendingPersonalityId = m.personalityId
            ingestStarted(runId: m.runId, startedAt: m.startedAt, resuming: true)
        }
        // Actual race: every engine below reads course position, not watch
        // distance. Identity on any other run.
        let metrics = CourseTracker.shared.apply(to: metrics)
        self.latest = metrics
        self.lastUpdateAt = .now
        // Keep the crash breadcrumb's clock current so recovery can tell a
        // 40-minute run that died from a 5-second mis-start. Self-throttled.
        UnfinishedRunStore.touch()
        updateFrozenDetection(metrics)
        // RACE DAY CORRAL. The watch holds the clock at zero until the gate
        // press; nothing below may run on queue time (a script opener in the
        // corral, a 100 m chart bucket full of standing still, a "metrics"
        // row at 0 m). The camera director and the live channel already run
        // from ingestStarted, so the corral is still on the record.
        if metrics.awaitingGate == true {
            // A tick sent just before the gate press can land after it (21 Oct
            // desk test: corral again for 13 s, "Gate" said twice). Once
            // crossed, never back in the corral: drop the stale tick.
            if gateCrossedAt != nil { return }
            if !awaitingGate {
                awaitingGate = true
                RunEventLog.shared.record("race.corral", "session live in the corral; race clock held")
            }
            LiveActivityController.shared.update(from: metrics, plan: ScriptPreviewStore.shared.currentPlan)
            return
        }
        if awaitingGate { ingestGateCrossed(runId: currentRunId ?? UUID(), at: metrics.gateCrossedAt ?? .now) }
        // Director runs FIRST so its predictions (next-milestone ETA,
        // protect window) are fresh when ScriptEngine fires and
        // ContextualCoach decides whether there's room for banter.
        RunDirector.shared.processTick(metrics)
        // Forward to the script engine so generated lines fire at the
        // right moments. No-op when the engine isn't active.
        ScriptEngine.shared.processTick(metrics)
        // ContextualCoach evaluates the same tick for reactive triggers
        // (HR spike, pace drop/surge, quiet stretch). It shares
        // ScriptEngine's cooldown via tryInject, so no double-talk.
        ContextualCoach.shared.processTick(metrics)
        // Jessica runs as a background producer: this pump keeps one line
        // pre-generated + pre-rendered and releases it into a quiet gap.
        // Decoupled from Ricky's cadence so she never races him.
        Conversation.shared.tick(metrics)
        // Snapshot into the per-100m live chart store. No-op if no
        // new bucket has been crossed.
        LiveRunChartStore.shared.ingest(metrics)
        // Emit a "metrics" telemetry event for the cloud dashboard's
        // performance charts. RunEventLog throttles this internally to
        // ~one row per 100m bucket OR ~10s — NOT one per 1Hz tick. Speed
        // is derived from pace (LiveMetrics carries no speed field):
        // m/s = 1000 / (sec/km).
        let speedMps: Double? = (metrics.currentPaceSecPerKm).flatMap { p in
            p > 0 ? 1000 / p : nil
        }
        RunEventLog.shared.recordMetrics(
            distanceMeters: metrics.distanceMeters,
            paceSecPerKm: metrics.currentPaceSecPerKm,
            hr: metrics.currentHeartRate,
            speedMps: speedMps
        )
        UIDevice.current.isBatteryMonitoringEnabled = true
        let phoneBattery = UIDevice.current.batteryLevel
        RunEventLog.shared.recordBattery(watch: metrics.watchBatteryLevel,
                                         phone: phoneBattery >= 0 ? Double(phoneBattery) : nil)
        // Live Activity (lock screen + Dynamic Island). Throttled
        // internally to ~1Hz.
        LiveActivityController.shared.update(
            from: metrics,
            plan: ScriptPreviewStore.shared.currentPlan
        )
    }

    /// A marker is worth resuming when it belongs to a real run that was
    /// alive recently. Six hours covers a marathon with margin; older is a
    /// run that ended without us and belongs to recovery, not resume.
    /// `allowTest` is true when the persisted test mode is `.real` (a test run
    /// he is actually running, just not written to Health): that run is as
    /// worth resuming as any other. A desk simulation (`.simulate`) died with
    /// the app and must not come back as a ghost.
    nonisolated static func markerIsResumable(_ m: UnfinishedRunStore.Marker, allowTest: Bool = false, now: Date = .now) -> Bool {
        (!m.isTest || allowTest)
            && now.timeIntervalSince(m.lastSeenAt) < 6 * 3600
            && now.timeIntervalSince(m.startedAt) < 8 * 3600
    }

    /// Set when the current run was re-keyed from the crash breadcrumb
    /// rather than started here. Harness B reads it.
    private(set) var resumedFromMarker = false

    func ingestStarted(runId: UUID, startedAt: Date, resuming: Bool = false) {
        endHandled = false
        resumedFromMarker = resuming
        // Dedupe: queued WC transports can replay workoutStarted (e.g.
        // a userInfo copy landing after the sendMessage copy). A repeat
        // of the current run must not reset the engines mid-run.
        if currentRunId == runId, isRunActive { return }

        // PHANTOM-RUN GUARD (the bug that started a ghost run on the summary
        // page). `startPhoneOnly` checks `canStartNewRun`, but the WATCH-driven
        // start paths — MirroringReceiver (.identity) and the WC start message —
        // funnel straight here with no guard. A stale/ghost watch session
        // re-announcing a run while a summary is presenting (or a different run
        // is active) must NOT kick off a new tracker. A *new* runId while
        // canStartNewRun is false == phantom → refuse, and tell the watch to
        // stop the ghost so it doesn't keep re-announcing.
        if runId != currentRunId, !RunOrchestrator.shared.canStartNewRun {
            // METRICS-BEFORE-IDENTITY (found on the simulator pair, 2026-10-14,
            // and live in builds 198-200): after a relaunch the watch's 1 Hz
            // stream lands before its workoutStarted/identity does, `ingest`
            // flips us to "running" with no runId, and this guard then read
            // the late identity as a phantom and ENDED THE LIVE WORKOUT. The
            // stream we are already showing IS this run: adopt it. Only a
            // known different run, or a summary on screen, is a phantom.
            if currentRunId == nil, isRunActive, !RunSummaryStore.shared.isPresenting {
                RunEventLog.shared.record("run.adoptUnkeyed",
                                          "identity arrived after metrics; adopting \(runId.uuidString.prefix(8))")
            } else {
                RunEventLog.shared.record(
                    "run.phantomBlocked",
                    "stale start ignored (summary up / run active)",
                    data: ["runId": runId.uuidString])
                PhoneSession.shared.sendStateEvent(.endWorkout)
                MirroringReceiver.shared.endFromPhone()
                return
            }
        }

        // Anti-double-tracking: if the user already fell back to
        // phone-only and the watch starts LATE (delayed delivery of the
        // original command), end the watch's run instead of running two
        // trackers at once. The phone-only run is the user's explicit
        // choice; the late watch run is a ghost.
        if PhoneWorkoutSession.shared.isActive {
            PhoneSession.shared.sendStateEvent(.endWorkout)
            return
        }

        // The last run's Home Base window ends where this run begins.
        PostRunWindow.shared.close(.newRun)

        // Settle the orchestrator's pending handover (adoption: any
        // fresh started run counts, even with a different runId).
        RunOrchestrator.shared.confirmWatchStarted(runId: runId)

        self.currentRunId = runId
        self.startedAt = startedAt
        self.lastFinishedWorkoutUUID = nil
        self.awaitingGate = false
        self.gateCrossedAt = nil

        // Open the per-run diagnostics log (events + voice archive).
        RunEventLog.shared.startRun(runId: runId)

        // Breadcrumb for crash recovery — see UnfinishedRunStore. Written
        // BEFORE anything that can fail, because its whole job is to survive
        // the failure.
        UnfinishedRunStore.mark(runId: runId, startedAt: startedAt,
                                runTypeRaw: pendingRunType.rawValue,
                                personalityId: pendingPersonalityId,
                                isTest: RunOrchestrator.shared.isTestRun)

        // Live "share back home", test runs included so desk tests are watched.
        LiveShareController.shared.startIfEnabled(
            runId: runId, isTest: RunOrchestrator.shared.isTestRun, startedAt: startedAt)

        // The soundtrack log for the race video.
        MusicTimeline.shared.start(runId: runId, startedAt: startedAt)
        // Hold the audio session for the whole run: in the background iOS may
        // refuse to hand it back after an idle release (19 Oct, 14 silent minutes).
        AudioPlaybackManager.shared.beginSustained()

        // In-run roast library: one batched call, cached for quiet-stretch
        // dispatch (intra-batch variety + no per-line LLM round-trip).
        RoastPool.shared.fetchIfNeeded(runType: pendingRunType)

        // Race mode: the Osmo starts rolling with the session (corral
        // included on race day) and is watched for the whole run.
        RaceCameraDirector.shared.runStarted(raceMode: RunOrchestrator.shared.raceMode)
        CourseTracker.shared.runStarted(raceMode: RunOrchestrator.shared.raceMode)

        // Safety net for the lost watch-End (run 3588B1AB): force-finalise a
        // run whose metrics stream has been dead for minutes.
        startEndSweep()
        let runTitle = RunTitleGenerator.title(forRunId: runId, date: startedAt, runType: pendingRunType)
        // The DEVICE's timezone is the source of truth for displaying run times
        // (the dashboard renders in this tz, not the viewer's browser / UTC).
        RunEventLog.shared.record(
            resuming ? "run.resume" : "run.start",
            "runType=\(pendingRunType.rawValue);isTest=\(RunOrchestrator.shared.isTestRun ? 1 : 0)"
                + (resuming ? ";from=marker" : "")
                // So the desk knows which build is on the road (18 Oct: I told him to install the one he had).
                + ";build=\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?")",
            data: ["name": runTitle, "tz": TimeZone.current.identifier])

        // Real-world surroundings for the coaches — outdoor runs only.
        // The desk simulator runs the SAME pipeline fed by a synthetic
        // route from RunSimulator, so location-grounded feedback can be
        // diagnosed without leaving the chair.
        if pendingRunType == .outdoor {
            if RunOrchestrator.shared.isSimulating {
                PlaceContext.shared.startSimulated()
            } else {
                PlaceContext.shared.start()
            }
        } else {
            // Treadmill: one-shot coarse location → city for ambient context
            // (no continuous tracking, so no bogus route). The VENUE is not
            // asserted from the guess — we seed the confirm popup with the
            // nearby candidates and let the runner tap the real one.
            // UI-test journeys: no location one-shot (the system prompt breaks
            // deterministic screenshots) — seed mock candidates instead so the
            // cohort card renders and is sim-verifiable. Real runs do the
            // one-shot capture.
            if AppEnv.uiTest {
                VenueConfirm.shared.begin(candidates: VenueConfirm.uiTestSeed)
            } else if resuming {
                // Mid-run relaunch: never re-ask where he is.
                Task { @MainActor in
                    if let v = await VenueLocator.shared.capture() {
                        PlaceContext.shared.setTreadmillContext(coord: v.coord, city: v.city)
                    }
                }
            } else {
                Task { @MainActor in
                    // The treadmill picker may already have settled this
                    // before the run started; keep the city fix, skip the ask.
                    let alreadyPicked = VenueConfirm.shared.resolved
                    if let v = await VenueLocator.shared.capture() {
                        PlaceContext.shared.setTreadmillContext(coord: v.coord, city: v.city)
                        if alreadyPicked {
                            if let name = PlaceContext.shared.treadmillVenue {
                                PlaceContext.shared.setConfirmedVenue(name)
                            }
                        } else {
                            VenueConfirm.shared.begin(candidates: v.venues)
                        }
                    }
                }
            }
        }

        // Hand the most-recently generated script to ScriptEngine so it
        // can begin firing lines on the upcoming live-metrics ticks.
        // The plan (distance / time / open) lives in ScriptPreviewStore
        // and was the basis for the script's structure.
        // Wipe the previous run's chart so the new run starts clean.
        LiveRunChartStore.shared.reset()

        if resuming {
            // Whatever script is cached belongs to a start that already
            // happened (or to a different run): starting it would replay the
            // opener and every km line. Start empty, then let the orchestrator
            // generate a full script and swap it in pre-marked to NOW.
            ScriptEngine.shared.start(
                script: GeneratedScript(scriptId: "resume-\(runId.uuidString.prefix(8))", model: "none", messages: []),
                plan: ScriptPreviewStore.shared.currentPlan
            )
            RunOrchestrator.shared.resumeScriptAfterRelaunch(
                runType: pendingRunType, personalityId: pendingPersonalityId)
        } else if let script = ScriptPreviewStore.shared.latest {
            ScriptEngine.shared.start(
                script: script,
                plan: ScriptPreviewStore.shared.currentPlan
            )
        }
        ContextualCoach.shared.start(runType: pendingRunType)
        RunDirector.shared.start(plan: ScriptPreviewStore.shared.currentPlan)
        AmbientProbe.shared.start()   // fetch + surface the real-time ambient context
        ControlRoomRecorder.shared.arm()
        LiveActivityController.shared.start(
            runId: runId,
            personalityId: pendingPersonalityId,
            runType: pendingRunType,
            plan: ScriptPreviewStore.shared.currentPlan,
            startedAt: startedAt
        )
    }

    // MARK: - End reconciliation (run 3588B1AB: the lost watch-End)
    //
    // Run-end delivery had a SINGLE point of failure: tapping End on the
    // watch sends `.workoutEnded` over WatchConnectivity, and the mirror's
    // `.ended` transition deliberately leaves finalisation to that message.
    // With WC down at that exact moment ("watch not connected"), the end
    // signal is simply LOST — the phone sat on a live run screen for an hour,
    // never uploaded, and kept pinging ambient. This sweep is the safety net:
    // a run whose metrics stream has been dead for minutes while nominally
    // .running is over, whether or not anyone told us. Salvage-end it.
    private var endSweepTask: Task<Void, Never>?
    /// Dead-stream threshold before force-ending. Generous: WC hiccups of
    /// 10-60s happen mid-run (the "watch reconnecting" banner); 2.5 minutes
    /// of TOTAL silence while .running means the workout is gone.
    /// A race waits 15 minutes: ending early leaves the rest of the race
    /// without a coach, because a returning watch does not restart it.
    private var endSalvageAfterSeconds: TimeInterval {
        RunOrchestrator.shared.raceMode.isRace ? 900 : 150
    }

    private func startEndSweep() {
        endSweepTask?.cancel()
        endSweepTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard let self, !Task.isCancelled else { return }
                _ = self.endReconciliationCheck()
            }
        }
    }

    // MARK: - Two channels, freshest wins

    /// The watch sends every tick over two channels. While both are running
    /// ticks, the run clock inside a tick says which is newer.
    private func bothRunning(_ m: LiveMetrics) -> LiveMetrics? {
        // Not in the corral: the race clock stands at zero there, so every
        // tick would look like a repeat.
        guard let l = latest, l.state == .running, m.state == .running,
              l.awaitingGate != true, m.awaitingGate != true else { return nil }
        return l
    }
    func isAhead(_ m: LiveMetrics) -> Bool { bothRunning(m).map { m.elapsed > $0.elapsed } ?? false }
    /// Older, or the very tick the other channel already delivered.
    func isBehind(_ m: LiveMetrics) -> Bool { bothRunning(m).map { m.elapsed <= $0.elapsed } ?? false }

    @ObservationIgnored private var wcAheadCount = 0
    @ObservationIgnored private var mirrorStaleCount = 0
    @ObservationIgnored private var lastLinkNote = Date.distantPast
    /// One line a minute at most, so a race log shows when the mirror lagged.
    func noteLink(wcAhead: Bool) {
        if wcAhead { wcAheadCount += 1 } else { mirrorStaleCount += 1 }
        guard Date().timeIntervalSince(lastLinkNote) >= 60 else { return }
        lastLinkNote = Date()
        RunEventLog.shared.record("watch.link", "mirror lagging: \(wcAheadCount) ticks taken from the direct channel, \(mirrorStaleCount) late mirror ticks dropped",
                                  data: ["wcAhead": String(wcAheadCount), "mirrorStale": String(mirrorStaleCount)])
        wcAheadCount = 0; mirrorStaleCount = 0
    }

    /// Internal (not private) so Harness B can drive it with synthetic clocks.
    /// Returns true when it salvage-ended the run.
    @discardableResult
    func endReconciliationCheck(now: Date = .now) -> Bool {
        guard isRunActive, let last = lastUpdateAt else { return false }
        // A paused run may legitimately stop streaming — never salvage pause.
        guard latest?.state == .running else { return false }
        let gap = now.timeIntervalSince(last)
        guard gap >= endSalvageAfterSeconds else { return false }
        RunEventLog.shared.record(
            "run.endLost",
            "no metrics for \(Int(gap))s while running — watch end signal lost; salvage-ending",
            data: ["gapS": String(Int(gap))])
        endNow()
        ingestEnded(workoutUUID: nil, salvagedRealRun: !RunOrchestrator.shared.isTestRun)
        return true
    }

    /// The gate press, from the watch event or inferred from the first
    /// metrics tick without `awaitingGate`. Idempotent.
    func ingestGateCrossed(runId: UUID, at: Date) {
        guard awaitingGate else { return }
        awaitingGate = false
        gateCrossedAt = at
        RunEventLog.shared.record("race.gate", "crossed the gate; race clock running",
                                  data: ["at": ISO8601DateFormatter().string(from: at)])
        RaceCameraDirector.shared.gateCrossed()
        // Local line, no proxy: the corral has no signal and the moment
        // must not pass in silence. Rendered to audio with the race pack.
        Speaker.shared.speak(RacePackLocalLines.gateCrossed, priority: .milestone, source: "home:gate",
                             dedupKey: "home:gate", expiresAfter: 60, voiceId: RemoteTTS.homeVoiceId)
    }

    func ingestPaused() {
        latest = latest?.with(state: .paused)
    }

    func ingestResumed() {
        latest = latest?.with(state: .running)
    }

    /// `workoutUUID` is nil for TEST / SIMULATED runs that intentionally
    /// wrote nothing to Apple Health — those persist a RunRecord straight
    /// from the live metrics instead of reading HealthKit back.
    /// Instant local end: flip the UI out of the run and present the summary
    /// the moment the user taps End — the real HealthKit teardown + the watch's
    /// `workoutEnded` confirmation run async behind the interstitial. Without
    /// this the phone sat on the run UI waiting seconds for the watch to
    /// confirm. `capture()` is idempotent, so the later `ingestEnded` is a no-op
    /// for the summary.
    func endNow() {
        guard isRunActive else { return }
        PostRunWindow.shared.openIfApplicable()
        resumedFromMarker = false
        awaitingGate = false
        gateCrossedAt = nil
        latest = latest?.with(state: .ended)   // isRunActive → false immediately
        RunSummaryStore.shared.capture()
        // The watch's confirmation can be lost; the banners must not wait on it.
        LiveActivityController.shared.end()
        if !PostRunWindow.shared.isOpen { ControlRoomRecorder.shared.disarm() }
    }

    /// End pressed on the watch: leave the run screen now. The watch's HealthKit
    /// save and its `workoutEnded` (with the UUID) follow; if that never lands,
    /// finalise from what we have. Keyed on runId because the message can also
    /// arrive late through the WC queue, after a newer run has started.
    func endOnWatchSignal(runId: UUID) {
        guard isRunActive, currentRunId == runId else { return }
        RunEventLog.shared.record("run.endSignal", "End pressed on the watch; ending now, workoutEnded to follow")
        PostRunWindow.shared.openIfApplicable()
        VoiceFeedbackQueue.shared.stopForRunEnd()
        endNow()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard let self, self.currentRunId == runId, !self.endHandled else { return }
            RunEventLog.shared.record("run.endFromSignal", "workoutEnded never arrived; finalising from the End signal")
            self.ingestEnded(workoutUUID: nil, salvagedRealRun: !RunOrchestrator.shared.isTestRun)
        }
    }

    /// Set once an end has been processed for the current run; a second end
    /// (mirror fallback racing the WC message, or vice versa) must not tear
    /// everything down twice. A late UUID is still adopted.
    private var endHandled = false

    func ingestEnded(workoutUUID: UUID?, salvagedRealRun: Bool = false) {
        if endHandled {
            RunEventLog.shared.record("run.endDuplicate", "second end signal ignored; uuid=\(workoutUUID?.uuidString.prefix(8) ?? "nil")")
            if let workoutUUID {
                lastFinishedWorkoutUUID = workoutUUID
                Task { await persistRun(workoutUUID: workoutUUID) }
            }
            return
        }
        endHandled = true
        PostRunWindow.shared.openIfApplicable()
        endSweepTask?.cancel()
        endSweepTask = nil
        // THE GATE (Qingdao, 2026-08-09). Persist the run to the database
        // RIGHT NOW, before a single line of presentation work runs.
        //
        // The old order was: capture() -> closing roast -> teardown -> persist.
        // So the record was written LAST, behind the most elaborate and most
        // network-dependent code in the app. The phone crashed generating the
        // closing speech and the run was simply never written — 7km+ gone,
        // even though HealthKit had it safe the whole time. Anything that runs
        // before the save is a single point of failure for the entire run, and
        // a roast is not worth that.
        //
        // persistRun(workoutUUID:) below adopts and enriches this row once
        // HealthKit propagates the real workout, so this costs one extra write
        // and buys immunity to every crash that follows it.
        persistProvisionalRecord()

        // Only NOW is it safe to say the run no longer needs recovering.
        UnfinishedRunStore.clear()
        self.lastFinishedWorkoutUUID = workoutUUID
        latest = latest?.with(state: .ended)
        AmbientProbe.shared.stop()

        // Snapshot everything the post-run summary needs WHILE it's still
        // live (chart samples, route + POIs, hearted lines) and kick off
        // the closing roast — before we tear the engines down below.
        RunSummaryStore.shared.capture()
        if PostRunWindow.shared.isOpen, let final = latest {
            HomeBaseReadout.shared.deliverClosing(metrics: final, runId: currentRunId)
        }

        // Capture the city BEFORE PlaceContext tears down, so the persisted
        // RunRecord notes where the run happened — including TREADMILL runs,
        // whose one-shot fix resolves a city even without a GPS trail (the
        // thing Nike never recorded indoors).
        pendingRunCity = PlaceContext.shared.runCity

        // Wind down the script engine — the "finish" trigger should
        // already have fired during a normal run. If the user ended
        // early, any unspoken lines just go quiet.
        ScriptEngine.shared.stop()
        ContextualCoach.shared.stop()
        Conversation.shared.stop()
        RunDirector.shared.stop()
        RaceCameraDirector.shared.runEnded()
        CourseTracker.shared.runEnded()
        awaitingGate = false
        PlaceContext.shared.stop()
        VenueConfirm.shared.reset()
        RoastPool.shared.reset()
        MusicTimeline.shared.end()
        let homeBaseStays = PostRunWindow.shared.isOpen
        if !homeBaseStays {
            if !PhoneWorkoutSession.shared.isActive { AudioPlaybackManager.shared.endSustained(release: false) }
            // stopAll ran while the session was still sustained, so nothing released it.
            VoiceFeedbackQueue.shared.releaseSessionWhenIdle()
        }
        LiveActivityController.shared.end()
        LiveShareController.shared.end(keepDownlink: homeBaseStays)
        if !homeBaseStays { ControlRoomRecorder.shared.disarm() }

        // Seal + upload the per-run diagnostics (events JSONL, pinned
        // voice audio). Fire-and-forget with retries inside.
        RunEventLog.shared.record("run.end", "workout=\(workoutUUID?.uuidString.prefix(8) ?? "test/sim")")
        RunEventLog.shared.endRun()

        guard let workoutUUID else {
            // No HealthKit workout UUID. Two cases: (a) test/sim runs, which
            // never write to Health; (b) a SALVAGED real run whose watch end
            // signal was lost — persist it from live metrics NOW (not flagged
            // test) so the run isn't hostage to a message that already died.
            // The watch still wrote the workout to Health; RunHistoryBackfill
            // can reconcile the HK record later.
            persistRunFromLive(isTest: !salvagedRealRun)
            return
        }
        // Kick off persistence in the background. HK may take a few
        // seconds to propagate the workout from watch to iPhone, so the
        // task retries with backoff.
        Task { await persistRun(workoutUUID: workoutUUID) }
    }

    /// THE GATE: write the run to the database the instant it ends, from live
    /// metrics alone, before any summary/roast/share work can fail.
    ///
    /// Distinct from `persistRunFromLive` (which is the terminal path for
    /// test/sim and salvaged runs and marks them accordingly): this is a
    /// deliberately provisional row for a REAL run that is about to be
    /// enriched by `persistRun(workoutUUID:)` once HealthKit propagates. If
    /// that enrichment never happens because the app dies first, this row is
    /// still a real, correct run in the founder's history — which is the whole
    /// point. Idempotent, so the later paths can't double-write.
    private func persistProvisionalRecord() {
        guard let runId = currentRunId, !RunOrchestrator.shared.isTestRun else { return }
        let context = PersistenceStore.shared.container.mainContext
        if let existing = try? context.fetch(FetchDescriptor<RunRecord>(
            predicate: #Predicate { $0.id == runId })), !existing.isEmpty { return }
        let dist = latest?.distanceMeters ?? 0
        let dur = latest?.elapsed ?? 0
        // A run that never really started isn't worth a history row.
        guard dist > 100 || dur > 60 else { return }

        // Persist the SERIES too, not just the headline numbers.
        //
        // The 29 and 31 August runs both crashed after the finish. The gate did
        // its job and the runs survived — but opening either showed an empty
        // page, because RunDetailView renders from EITHER a HealthKit workout
        // OR a stored series, and a provisional row had neither. So the run was
        // saved and unreadable, which the founder rightly called humiliating.
        // Everything below is already in memory at this moment; not writing it
        // was the whole defect.
        var series = StoredRunSeries()
        LiveRunChartStore.shared.finishPartialBucket(latest)
        for sample in LiveRunChartStore.shared.samples {
            if let h = sample.heartRate, h > 0 { series.hr.append(.init(t: sample.recordedAt, v: h)) }
            if let pace = sample.paceSecPerKm, pace > 0 { series.pace.append(.init(t: sample.recordedAt, v: pace)) }
        }
        series.trail = PlaceContext.shared.trail.map {
            .init(lat: $0.coord.latitude, lon: $0.coord.longitude, kmh: $0.kmh, hr: $0.hr)
        }
        let record = RunRecord(
            id: runId,
            startedAt: startedAt ?? .now,
            endedAt: .now,
            personality: pendingPersonalityId,
            isTestData: false,
            healthKitWorkoutUUID: nil,
            runTypeRaw: pendingRunType.rawValue,
            raceModeRaw: RunOrchestrator.shared.raceMode.rawValue,
            gateCrossedAt: gateCrossedAt,
            cachedDistanceMeters: dist,
            cachedDurationSeconds: dur,
            cachedAvgPaceSecPerKm: dist > 0 ? dur / (dist / 1000) : 0,
            cachedEnergyKcal: latest?.energyKcal ?? 0,
            seriesBlob: try? JSONEncoder().encode(series)
        )
        record.city = PlaceContext.shared.runCity
        context.insert(record)
        try? context.save()
        RunEventLog.shared.record(
            "run.provisionalSaved",
            String(format: "%.2f km / %.0f s / %d hr / %d pace / %d trail persisted before summary work",
                   dist / 1000, dur, series.hr.count, series.pace.count, series.trail.count))
    }

    /// Persist a RunRecord straight from live metrics (no HK workout UUID):
    /// test/sim runs (isTest: true) and SALVAGED real runs whose watch end
    /// signal was lost (isTest: false).
    private func persistRunFromLive(isTest: Bool) {
        let context = PersistenceStore.shared.container.mainContext
        let id = currentRunId ?? UUID()
        if let existing = try? context.fetch(FetchDescriptor<RunRecord>(
            predicate: #Predicate { $0.id == id })), !existing.isEmpty { return }
        let dist = latest?.distanceMeters ?? 0
        let dur = latest?.elapsed ?? 0
        // Persist the chart series + trail so History can render this test run
        // (no HealthKit workout to read back from).
        var series = StoredRunSeries()
        LiveRunChartStore.shared.finishPartialBucket(latest)
        for s in LiveRunChartStore.shared.samples {
            if let h = s.heartRate, h > 0 { series.hr.append(.init(t: s.recordedAt, v: h)) }
            if let p = s.paceSecPerKm, p > 0 { series.pace.append(.init(t: s.recordedAt, v: p)) }
        }
        series.trail = PlaceContext.shared.trail.map {
            .init(lat: $0.coord.latitude, lon: $0.coord.longitude, kmh: $0.kmh, hr: $0.hr)
        }
        let record = RunRecord(
            id: id,
            startedAt: startedAt ?? .now,
            endedAt: .now,
            personality: pendingPersonalityId,
            isTestData: isTest,
            healthKitWorkoutUUID: nil,
            runTypeRaw: pendingRunType.rawValue,
            raceModeRaw: RunOrchestrator.shared.raceMode.rawValue,
            gateCrossedAt: gateCrossedAt,
            cachedDistanceMeters: dist,
            cachedDurationSeconds: dur,
            cachedAvgPaceSecPerKm: dist > 0 ? dur / (dist / 1000) : 0,
            cachedEnergyKcal: 0,
            seriesBlob: try? JSONEncoder().encode(series)
        )
        record.city = pendingRunCity
        context.insert(record)
        try? context.save()
    }

    /// Fetch the workout from HealthKit and write a `RunRecord` row.
    /// Idempotent: if a record with the same HK UUID already exists,
    /// it is updated rather than duplicated.
    private func persistRun(workoutUUID: UUID) async {
        guard let workout = try? await HealthKitReader.shared.fetchWorkoutWithRetry(uuid: workoutUUID) else {
            // We can still create a stub record so the run isn't lost;
            // the cached fields will be 0 until HK syncs and the user
            // pulls to refresh (a future affordance).
            createStubRecord(workoutUUID: workoutUUID)
            return
        }

        let context = PersistenceStore.shared.container.mainContext

        // Pull denormalised fields out of HK.
        let distance = HealthKitReader.shared.distanceMeters(workout)
        let energy = HealthKitReader.shared.energyKcal(workout)
        let runType = HealthKitReader.shared.runType(workout)
        // Test either from the HK workout metadata OR the start-screen toggle.
        let isTest = HealthKitReader.shared.isTestData(workout) || RunOrchestrator.shared.isTestRun
        let aarcId = HealthKitReader.shared.aarcRunId(workout) ?? currentRunId ?? UUID()
        let duration = workout.duration
        let avgPace = (distance > 0) ? duration / (distance / 1000) : 0

        // Match on the HK workout first, then fall back to the run id so we
        // ADOPT the provisional row written at the top of ingestEnded (it has
        // no HK UUID yet). Without the fallback the gate would produce a
        // duplicate run for every finish.
        let byWorkout = try? context.fetch(
            FetchDescriptor<RunRecord>(
                predicate: #Predicate { $0.healthKitWorkoutUUID == workoutUUID }
            )
        )
        let provisional = byWorkout?.first ?? (try? context.fetch(
            FetchDescriptor<RunRecord>(predicate: #Predicate { $0.id == aarcId })
        ))?.first

        let savedRecord: RunRecord
        if let record = provisional {
            record.healthKitWorkoutUUID = workoutUUID
            record.startedAt = workout.startDate
            record.endedAt = workout.endDate
            record.cachedDistanceMeters = distance
            record.cachedDurationSeconds = duration
            record.cachedAvgPaceSecPerKm = avgPace
            record.cachedEnergyKcal = energy
            record.runTypeRaw = runType.rawValue
            record.isTestData = isTest
            savedRecord = record
        } else {
            let record = RunRecord(
                id: aarcId,
                startedAt: workout.startDate,
                endedAt: workout.endDate,
                personality: "roast_coach",  // §1.5 will source this properly
                isTestData: isTest,
                healthKitWorkoutUUID: workoutUUID,
                runTypeRaw: runType.rawValue,
                cachedDistanceMeters: distance,
                cachedDurationSeconds: duration,
                cachedAvgPaceSecPerKm: avgPace,
                cachedEnergyKcal: energy
            )
            record.city = pendingRunCity
        context.insert(record)
            savedRecord = record
        }

        try? context.save()

        // Push the latest snapshot to the App Group so the home-screen
        // widget can show this run. Splits (pace + HR) derived from
        // the in-run chart store BEFORE it resets for the next run.
        // We send BOTH per-km (for legacy widget code paths) AND the
        // fine per-100m series (for the smooth chart line).
        let splits = LastRunSnapshotStore.splitsFromLiveStore()
        let fine = LastRunSnapshotStore.fineSeriesFromLiveStore()
        LastRunSnapshotStore.write(
            from: savedRecord,
            paceSplits: splits.pace,
            hrSplits: splits.hr,
            paceFine: fine.pace,
            hrFine: fine.hr
        )
    }

    private func createStubRecord(workoutUUID: UUID) {
        let context = PersistenceStore.shared.container.mainContext
        let id = currentRunId ?? UUID()
        let existing = try? context.fetch(
            FetchDescriptor<RunRecord>(predicate: #Predicate { $0.id == id })
        )
        guard existing?.isEmpty ?? true else { return }
        let record = RunRecord(
            id: id,
            startedAt: startedAt ?? .now,
            endedAt: .now,
            personality: "roast_coach",
            isTestData: false,
            healthKitWorkoutUUID: workoutUUID,
            runTypeRaw: latest?.lastSplit == nil ? "outdoor" : "outdoor",
            cachedDistanceMeters: latest?.distanceMeters ?? 0,
            cachedDurationSeconds: latest?.elapsed ?? 0,
            cachedAvgPaceSecPerKm: latest?.avgPaceSecPerKm ?? 0,
            cachedEnergyKcal: latest?.energyKcal ?? 0
        )
        record.city = pendingRunCity
        context.insert(record)
        try? context.save()

        // Push a best-effort snapshot off the stub so the home-screen
        // widget shows something while HK syncs in the background.
        let splits = LastRunSnapshotStore.splitsFromLiveStore()
        let fine = LastRunSnapshotStore.fineSeriesFromLiveStore()
        LastRunSnapshotStore.write(
            from: record,
            paceSplits: splits.pace,
            hrSplits: splits.hr,
            paceFine: fine.pace,
            hrFine: fine.hr
        )
    }
}

private extension LiveMetrics {
    func with(state newState: WorkoutState) -> LiveMetrics {
        LiveMetrics(
            elapsed: elapsed,
            distanceMeters: distanceMeters,
            currentPaceSecPerKm: currentPaceSecPerKm,
            avgPaceSecPerKm: avgPaceSecPerKm,
            currentHeartRate: currentHeartRate,
            energyKcal: energyKcal,
            cadenceStepsPerMinute: cadenceStepsPerMinute,
            lastSplit: lastSplit,
            state: newState,
            watchBatteryLevel: watchBatteryLevel,
            awaitingGate: awaitingGate,
            gateCrossedAt: gateCrossedAt
        )
    }
}
