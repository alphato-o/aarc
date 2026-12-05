import Foundation
import HealthKit
import CoreLocation
import WatchKit
import AARCKit

/// The watch-side workout owner. Hosts the `HKWorkoutSession`,
/// `HKLiveWorkoutBuilder`, and `HKWorkoutRouteBuilder`. Publishes a
/// `LiveMetrics` snapshot at 1 Hz that the watch UI binds to (and that
/// will, in §1.2, be streamed to the iPhone via WatchConnectivity).
///
/// Apple owns all tracking: distance, pace, HR, energy, route smoothing.
/// We observe what the builder publishes and compute one trivial derived
/// value (current pace = distance delta / time delta over a 30 s window).
/// User-facing phases of a run on the watch — distinct from
/// `WorkoutState` (which mirrors HK's session state). The phase covers
/// the pre-workout flow (preparing, counting down) that has no HK
/// concept yet.
public enum WorkoutPhase: String, Sendable {
    case idle
    case preparing      // waiting for phone to generate the script
    case countingDown   // 3-2-1-GO before HK session begins
    case running
    case paused
    case ended
    case error          // script generation or HK auth failed
}

@Observable
@MainActor
final class WorkoutSessionHost: NSObject {
    static let shared = WorkoutSessionHost()

    // Published state for the UI.
    var state: WorkoutState = .idle
    var phase: WorkoutPhase = .idle
    var liveMetrics: LiveMetrics = .zero
    /// Rolling HR/speed samples for the in-run Chart page.
    var chartSamples: [WatchChartSample] = []
    var lastError: String?

    /// Countdown seconds remaining (3, 2, 1, then 0 → start). UI binds.
    var countdownRemaining: Int = 0
    private var countdownTask: Task<Void, Never>?

    /// Race day (founder, 2026-10-16): the session starts in the start corral
    /// (GPS warm, HR running, camera rolling) but the race clock starts when
    /// he presses "crossed the gate". Until then the published metrics hold
    /// elapsed/distance at zero; after it they are the raw builder values
    /// minus what stood on the clock at the gate. HealthKit keeps the whole
    /// session, queue included; the race is what the phone sees.
    var awaitingGate = false
    var gateCrossedAt: Date?
    /// Raw session clock while in the corral, for the wrist display.
    var corralElapsed: TimeInterval = 0
    private var pendingWaitForGate = false
    private struct GateOffset: Codable {
        let elapsed: Double, distance: Double, energy: Double, steps: Double, at: Date
    }
    private var gateOffset: GateOffset?

    /// Watchdog for the `.preparing` phase: if the phone doesn't answer
    /// (scriptReady/scriptFailed) within this window, surface an error
    /// with a "start without coach" escape — the watch must NEVER wedge
    /// waiting on the phone (local-first rule). Field incident: a wedged
    /// WC link left the watch spinning in preparing indefinitely.
    private var preparingWatchdog: Task<Void, Never>?
    private let preparingTimeoutSeconds: TimeInterval = 15

    /// Pending parameters captured during preparing phase, used when
    /// the countdown completes and we actually start the HK session.
    private var pendingRunType: RunType = .treadmill
    private var pendingRunId: UUID?
    private var pendingIsTestData: Bool = true
    private var pendingSkipHealthKitWrite: Bool = false
    /// False for phone-initiated background starts: an auth sheet can't
    /// present without an active scene, and awaiting it wedges the phase
    /// machine. Those starts fail fast with a clear error instead.
    private var pendingAllowAuthPrompt: Bool = true

    // Identity for this run — stamped into HK metadata at finalise.
    var currentRunId: UUID?
    var currentRunIsTestData: Bool = true
    var currentRunType: RunType = .outdoor

    /// Raw GPS trail for the on-watch route map (WGS-84; the watch map is a
    /// self-relative Canvas drawing, so datum is irrelevant). Downsampled.
    /// True while MIRRORING a phone desk-test sim run (display-only, no HK).
    var isSimDisplay = false

    /// The post-run glance. Owned here, not by the run view: the root swaps the
    /// run view out when the phase goes idle, which stranded a cover presented
    /// from it (Tianjin finish, 25 Oct: Done did nothing, the watch stuck).
    struct FinishedRun {
        let points: [WatchTrailPoint]
        let metrics: LiveMetrics
        let at: Date
    }
    var finishedRun: FinishedRun?

    /// One HealthKit recovery call at a time: overlapping calls failed with
    /// "Task server endpoint already exists" in the Tianjin corral.
    private var recovering = false

    var routeTrail: [CLLocationCoordinate2D] = []
    /// Trail with per-point speed/HR + a MapKit-display (GCJ in China) coord,
    /// for the performance-hued route on the in-run map.
    var routeTrailPoints: [WatchTrailPoint] = []
    private func appendTrail(_ locs: [CLLocation]) {
        for l in locs {
            if let last = routeTrail.last {
                let d = CLLocation(latitude: last.latitude, longitude: last.longitude).distance(from: l)
                if d < 10 { continue }
            }
            routeTrail.append(l.coordinate)
            routeTrailPoints.append(WatchTrailPoint(
                coord: ChinaCoordinateTransform.displayCoordinate(l.coordinate),
                kmh: l.speed >= 0 ? l.speed * 3.6 : nil,
                hr: liveMetrics.currentHeartRate))
        }
        if routeTrail.count > 600 { routeTrail.removeFirst(routeTrail.count - 600) }
        if routeTrailPoints.count > 600 { routeTrailPoints.removeFirst(routeTrailPoints.count - 600) }
    }

    // Diagnostics (visible on the active-run view's debug section).
    /// When the workout-builder delegate last fired with new samples.
    var lastSampleEventAt: Date?
    /// Cumulative count of sample-collection events per quantity type
    /// (e.g. "HKQuantityTypeIdentifierHeartRate" -> 12).
    var samplesPerType: [String: Int] = [:]
    /// Most recent set of types the delegate reported.
    var lastCollectedTypeShortNames: [String] = []
    /// HK authorisation status per type we care about, snapshot at start.
    var hkAuthSnapshot: [String: String] = [:]

    // HK plumbing.
    private var session: HKWorkoutSession?
    private var builder: HKLiveWorkoutBuilder?
    private var routeBuilder: HKWorkoutRouteBuilder?
    private var location: LocationProvider?

    private var startedAt: Date?
    private var ticker: Task<Void, Never>?
    private var lastPublishedSplitKm: Int = 0

    private var distanceWindow: [(Date, Double)] = []  // for current-pace derivation
    private var stepWindow: [(Date, Double)] = []      // for cadence derivation

    private var healthStore: HKHealthStore { HealthKitClient.shared.store }

    // MARK: - Lifecycle

    /// Begin the prepare → countdown → run flow, asking the phone to
    /// generate a script while the user waits on the spinner. Called by
    /// the watch UI button OR triggered remotely by a phone-initiated
    /// startWorkout (in which case the script is already done and
    /// `prepareScriptOnPhone: false` skips straight to the countdown).
    func beginRun(
        runType: RunType,
        runId: UUID = UUID(),
        isTestData: Bool = false,
        skipHealthKitWrite: Bool = false,
        personalityId: String = "roast_coach",
        prepareScriptOnPhone: Bool = true,
        skipCountdown: Bool = false,
        waitForGate: Bool = false
    ) async {
        // Phase guard HERE (not only at call sites): two delivery paths
        // (appContext consumption + the startWatchApp handle() fallback)
        // can race onto MainActor — the second caller must be a no-op,
        // not a countdown restart that clobbers pendingRunId.
        guard phase == .idle || phase == .ended || phase == .error else { return }

        self.pendingRunType = runType
        self.pendingRunId = runId
        self.pendingIsTestData = isTestData
        self.pendingSkipHealthKitWrite = skipHealthKitWrite
        self.pendingWaitForGate = waitForGate

        if skipCountdown {
            // Phone-initiated (NRC pattern): the user expressed intent on
            // the phone seconds ago and the watch is likely wrist-down in
            // a background launch — a 3-2-1 nobody sees only delays
            // workoutStarted and widens every launch race. Start NOW.
            // No auth prompt either: a permission sheet can't present on
            // a background launch and the await would wedge the phase
            // machine at countingDown forever.
            phase = .countingDown
            countdownRemaining = 0
            pendingAllowAuthPrompt = false
            await startSessionFromCountdown()
            return
        }
        pendingAllowAuthPrompt = true

        if prepareScriptOnPhone {
            self.phase = .preparing
            self.lastError = nil
            // Ask the phone to generate. The phone's PhoneSession route
            // handler will reply with .scriptReady or .scriptFailed,
            // which call into onScriptReady() / onScriptFailed() below.
            WatchSession.shared.sendStateEvent(
                .prepareWorkout(runId: runId, runType: runType, personalityId: personalityId)
            )
            // Watchdog: never wedge in preparing. If the phone doesn't
            // answer in time, surface an error with a one-tap
            // "start without coach" escape — the run is local-first.
            preparingWatchdog?.cancel()
            preparingWatchdog = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(self?.preparingTimeoutSeconds ?? 15))
                guard let self, !Task.isCancelled, self.phase == .preparing else { return }
                self.lastError = "iPhone didn't answer. Start without the coach — it can join later."
                self.phase = .error
            }
        } else {
            // Phone already has the script (phone-initiated flow);
            // jump straight to the countdown.
            beginCountdown()
        }
    }

    /// Phone replied that the script is ready. Move to countdown.
    /// Called by WatchSession on receipt of .scriptReady.
    func onScriptReady() {
        guard phase == .preparing else { return }
        preparingWatchdog?.cancel()
        preparingWatchdog = nil
        beginCountdown()
    }

    /// Phone failed to generate. Surface the error; user can retry or
    /// skip the coach by tapping Start again from the error state.
    func onScriptFailed(reason: String) {
        guard phase == .preparing else { return }
        preparingWatchdog?.cancel()
        preparingWatchdog = nil
        self.lastError = reason
        self.phase = .error
    }

    /// Cancel the prepare/countdown flow before it becomes a real
    /// workout (e.g. user changed their mind during the spinner).
    func cancelPreparation() {
        preparingWatchdog?.cancel()
        preparingWatchdog = nil
        countdownTask?.cancel()
        countdownTask = nil
        phase = .idle
        lastError = nil
        pendingRunId = nil
    }

    /// Local-first escape hatch: start tracking NOW with whatever
    /// parameters are pending, without waiting for the phone. The coach
    /// attaches automatically once `workoutStarted` reaches the phone
    /// (its engines key off that event). Reachable from the preparing
    /// timeout / error screens.
    func startWithoutCoach() {
        preparingWatchdog?.cancel()
        preparingWatchdog = nil
        lastError = nil
        beginCountdown()
    }

    /// Phone fell back to phone-only and cancelled this start. If we're
    /// still pending/counting down the same run, abandon it; if the run
    /// just started (late delivery race), end + discard so the user
    /// never gets a ghost workout double-tracked alongside phone-only.
    func cancelRemoteStart(runId: UUID) {
        if (phase == .preparing || phase == .countingDown), pendingRunId == runId {
            cancelPreparation()
            return
        }
        if phase == .running, currentRunId == runId,
           let startedAt, Date().timeIntervalSince(startedAt) < 60 {
            Task { _ = await endRun() }
        }
    }

    private func beginCountdown() {
        phase = .countingDown
        countdownRemaining = 3
        countdownTask?.cancel()
        countdownTask = Task { @MainActor [weak self] in
            for n in stride(from: 3, through: 1, by: -1) {
                guard let self, !Task.isCancelled else { return }
                self.countdownRemaining = n
                try? await Task.sleep(for: .seconds(1))
            }
            guard let self, !Task.isCancelled else { return }
            self.countdownRemaining = 0
            await self.startSessionFromCountdown()
        }
    }

    private func startSessionFromCountdown() async {
        do {
            try await start(
                locationType: pendingRunType == .treadmill ? .indoor : .outdoor,
                runId: pendingRunId ?? UUID(),
                isTestData: pendingIsTestData,
                skipHealthKitWrite: pendingSkipHealthKitWrite
            )
        } catch {
            self.lastError = error.localizedDescription
            self.phase = .error
            WatchBreadcrumbs.shared.drop("start FAILED: \(error.localizedDescription)")
        }
    }

    /// Direct-start path retained as a fallback for tests / no-coach
    /// runs. Skips the prepare + countdown flow entirely.
    func startOutdoorRun(
        runId: UUID = UUID(),
        isTestData: Bool,
        skipHealthKitWrite: Bool
    ) async throws {
        try await start(locationType: .outdoor, runId: runId, isTestData: isTestData, skipHealthKitWrite: skipHealthKitWrite)
    }

    func startTreadmillRun(
        runId: UUID = UUID(),
        isTestData: Bool,
        skipHealthKitWrite: Bool
    ) async throws {
        try await start(locationType: .indoor, runId: runId, isTestData: isTestData, skipHealthKitWrite: skipHealthKitWrite)
    }

    private func start(
        locationType: HKWorkoutSessionLocationType,
        runId: UUID,
        isTestData: Bool,
        skipHealthKitWrite: Bool
    ) async throws {
        // Throw instead of silently returning: a silent return here left
        // the phase machine stranded in .countingDown with no exit. The
        // countdown path catches and surfaces this as .error.
        guard state == .idle || state == .ended else {
            throw WorkoutHostError.alreadyActive
        }
        finishedRun = nil

        // Auth pre-flight. Already authorized → skip the request entirely
        // (removes a hang surface from every run). Not authorized → only
        // prompt when a user is actually looking (manual starts); a
        // background phone-initiated start throws a clear error instead
        // of wedging on a sheet that can never present.
        if !HealthKitClient.shared.canHostWorkouts {
            guard pendingAllowAuthPrompt else {
                throw WorkoutHostError.healthKitNotAuthorized
            }
            try await HealthKitClient.shared.requestAuthorization()
        }

        let config = HKWorkoutConfiguration()
        config.activityType = .running
        config.locationType = locationType

        let session = try HKWorkoutSession(healthStore: healthStore, configuration: config)
        let builder = session.associatedWorkoutBuilder()
        let dataSource = HKLiveWorkoutDataSource(healthStore: healthStore, workoutConfiguration: config)

        // Belt-and-suspenders: even though the data source is supposed
        // to auto-enable types for .running, in practice some setups
        // come up without HR / distance / energy populated. Explicit
        // enable removes the ambiguity.
        for id in Self.typesToCollect {
            if let type = HKObjectType.quantityType(forIdentifier: id) {
                dataSource.enableCollection(for: type, predicate: nil)
            }
        }

        builder.dataSource = dataSource
        session.delegate = self
        builder.delegate = self

        self.session = session
        self.builder = builder
        self.currentRunId = runId
        self.currentRunIsTestData = isTestData
        self.currentRunType = (locationType == .indoor) ? .treadmill : .outdoor
        self.skipHealthKitWriteForCurrentRun = skipHealthKitWrite
        self.startedAt = .now
        self.lastPublishedSplitKm = 0
        self.distanceWindow = []
        self.lastError = nil
        self.lastSampleEventAt = nil
        self.samplesPerType = [:]
        self.lastCollectedTypeShortNames = []
        self.hkAuthSnapshot = snapshotAuthStatus(for: Self.typesToCollect)

        // Mirror to the iPhone BEFORE starting the activity (Apple's
        // multi-device pattern, watchOS 10+). The system launches the
        // iPhone app in the background to receive the mirrored session,
        // keeps run state in sync natively, and auto-reconnects after
        // Bluetooth drops — the WC link stays as a redundant fallback.
        // Best-effort: mirroring failing must never block the run.
        // Bounded at 3 s: an unanswered mirror call held the run before
        // startActivity, the likeliest cause of the 19 Oct start freeze. The
        // call keeps going in the background and WC carries the run anyway.
        let mirror = await withCheckedContinuation { (cont: CheckedContinuation<String, Never>) in
            let once = MirrorOnce(cont)
            Task { @MainActor in
                do { try await session.startMirroringToCompanionDevice(); once.resume("mirror ok") }
                catch { once.resume("mirror err: \(error)") }
            }
            Task { try? await Task.sleep(for: .seconds(3)); once.resume("mirror pending after 3 s; started without it") }
        }
        WatchBreadcrumbs.shared.drop(mirror)
        lastError = nil  // not user-facing; WC still carries the run

        let beginDate = Date()
        session.startActivity(with: beginDate)
        try await builder.beginCollection(at: beginDate)
        WatchBreadcrumbs.shared.drop("beginCollection ok")

        if locationType == .outdoor {
            self.routeTrail = []
            self.routeTrailPoints = []
            self.routeBuilder = HKWorkoutRouteBuilder(healthStore: healthStore, device: nil)
            self.location = LocationProvider { [weak self] locs in
                // Same bar as the phone-only path: a cold fix with 100 m
                // error is not part of the route Health keeps forever.
                let usable = locs.filter { $0.horizontalAccuracy > 0 && $0.horizontalAccuracy < 30 }
                guard !usable.isEmpty else { return }
                Task { @MainActor in
                    self?.routeBuilder?.insertRouteData(usable) { _, _ in }
                    self?.appendTrail(usable)
                }
            }
            self.location?.start()
        }

        state = .running
        gateOffset = nil
        gateCrossedAt = nil
        awaitingGate = pendingWaitForGate
        pendingWaitForGate = false
        UserDefaults.standard.set(awaitingGate, forKey: Self.persistedAwaitingGateKey)
        UserDefaults.standard.removeObject(forKey: Self.persistedGateOffsetKey)
        startTicker()
        WatchBreadcrumbs.shared.drop("session running \(currentRunType.rawValue)\(awaitingGate ? " (corral)" : "")")

        // Persist run identity so a crash-relaunch (handleActiveWorkoutRecovery)
        // can reattach with the same runId.
        UserDefaults.standard.set(runId.uuidString, forKey: Self.persistedRunIdKey)
        UserDefaults.standard.set(currentRunType.rawValue, forKey: Self.persistedRunTypeKey)

        // Subtle "your watch is now tracking" cue — .start is the
        // semantically correct workout haptic, and haptics are reliable
        // here because the workout session is active.
        WKInterfaceDevice.current().play(.start)

        // Tell the phone the workout has started. Two channels:
        // mirroring identity payload (modern) + WC event (fallback).
        sendMirror(.identity(
            runId: runId,
            runType: currentRunType,
            personalityId: "roast_coach",
            startedAt: startedAt ?? .now
        ))
        WatchSession.shared.sendStateEvent(
            .workoutStarted(runId: runId, startedAt: startedAt ?? .now)
        )
    }

    /// Re-announce the live run to the phone. Called when the phone asks
    /// (it relaunched mid-run and adopted our mirrored session with no
    /// runId of its own) and whenever WC reachability comes back. Both
    /// channels, same as the original announcement, so whichever transport
    /// is alive carries it. No-op when nothing is running.
    func resendIdentityIfRunning() {
        guard session != nil, state == .running || state == .paused, let runId = currentRunId else { return }
        WatchBreadcrumbs.shared.drop("identity resent \(runId.uuidString.prefix(8))")
        sendMirror(.identity(
            runId: runId,
            runType: currentRunType,
            personalityId: "roast_coach",
            startedAt: startedAt ?? .now
        ))
        WatchSession.shared.sendStateEvent(
            .workoutStarted(runId: runId, startedAt: startedAt ?? .now)
        )
    }

    // MARK: - Mirroring data channel

    private static let persistedRunIdKey = "aarc.run.persistedRunId"
    private static let persistedRunTypeKey = "aarc.run.persistedRunType"
    private static let lastEndedAtKey = "aarc.run.lastEndedAt"
    private static let persistedAwaitingGateKey = "aarc.run.persistedAwaitingGate"
    private static let persistedGateOffsetKey = "aarc.run.persistedGateOffset"

    // MARK: - Race gate

    /// "Crossed the gate": freeze what the builder shows right now as the
    /// offset, so every later tick is race-relative. Idempotent. Survives a
    /// crash via UserDefaults (see recoverActiveSession).
    func crossGate() {
        guard awaitingGate, let builder else { return }
        let offset = GateOffset(
            elapsed: builder.elapsedTime,
            distance: quantitySum(.distanceWalkingRunning, unit: .meter()),
            energy: quantitySum(.activeEnergyBurned, unit: .kilocalorie()),
            steps: quantitySum(.stepCount, unit: .count()),
            at: Date())
        gateOffset = offset
        gateCrossedAt = offset.at
        awaitingGate = false
        lastPublishedSplitKm = 0
        chartSamples = []
        if let data = try? JSONEncoder().encode(offset) {
            UserDefaults.standard.set(data, forKey: Self.persistedGateOffsetKey)
        }
        UserDefaults.standard.set(false, forKey: Self.persistedAwaitingGateKey)
        WKInterfaceDevice.current().play(.success)
        WatchBreadcrumbs.shared.drop("gate crossed at \(Int(offset.elapsed))s / \(Int(offset.distance))m")
        if let runId = currentRunId {
            WatchSession.shared.sendStateEvent(.gateCrossed(runId: runId, at: offset.at))
        }
        refreshMetrics()
    }

    private func restoreGateState() {
        awaitingGate = UserDefaults.standard.bool(forKey: Self.persistedAwaitingGateKey)
        if let data = UserDefaults.standard.data(forKey: Self.persistedGateOffsetKey),
           let offset = try? JSONDecoder().decode(GateOffset.self, from: data) {
            gateOffset = offset
            gateCrossedAt = offset.at
        }
    }
    private let mirrorEncoder = JSONEncoder()

    /// Best-effort send over the mirrored session's data channel.
    ///
    /// The channel is reliable and in order, so on a slow Bluetooth link
    /// (talk-back mic open, a race crowd) a 1 Hz stream backs up and the
    /// phone replays it minutes late: the Tianjin "bursts", kilometre calls
    /// 800 m behind. A metrics tick is only sent once the one before it has
    /// left; the next tick carries a fresh snapshot anyway. Ticks with a
    /// kilometre split, and everything that is not metrics, always go.
    private func sendMirror(_ payload: MirrorPayload) {
        guard let session, let data = try? mirrorEncoder.encode(payload) else { return }
        let gated: Bool
        if case .metrics(let m) = payload, m.lastSplit == nil {
            if let since = mirrorBusySince, Date().timeIntervalSince(since) < 4 {
                mirrorSkipped += 1
                return
            }
            mirrorBusySince = Date()
            gated = true
        } else {
            gated = false
        }
        // @Sendable: HealthKit invokes this on a background queue; an
        // inferred-@MainActor closure would trap there (same libdispatch
        // assert class as the 2026-06-11 phone crash).
        let onDone: @Sendable (Bool, (any Error)?) -> Void = { [weak self] _, _ in
            // Errors here just mean "not mirroring right now" — the WC
            // path still carries the metrics; nothing to recover.
            guard gated else { return }
            Task { @MainActor [weak self] in self?.mirrorBusySince = nil }
        }
        session.sendToRemoteWorkoutSession(data: data, completion: onDone)
    }
    private var mirrorBusySince: Date?
    private(set) var mirrorSkipped = 0

    /// Crash recovery: watchOS relaunches us via
    /// WatchAppDelegate.handleActiveWorkoutRecovery when the app died
    /// mid-workout. Reattach to the live session so the run continues
    /// instead of leaving a zombie session that blocks future starts.
    func recoverActiveSession() {
        // Already attached to a session → nothing to recover.
        guard session == nil, !recovering else { return }
        // A run we ended ourselves minutes ago: endRun owns that teardown, and a
        // recovery racing it grabbed the ending session at the Tianjin finish.
        if UserDefaults.standard.string(forKey: Self.persistedRunIdKey) == nil,
           let endedAt = UserDefaults.standard.object(forKey: Self.lastEndedAtKey) as? Double,
           Date().timeIntervalSince1970 - endedAt < 600 {
            return
        }
        recovering = true
        // Explicitly @Sendable — HealthKit calls back on a background queue.
        let completion: @Sendable (HKWorkoutSession?, (any Error)?) -> Void = { [weak self] session, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.recovering = false
                if let error {
                    self.lastError = "Recovery failed: \(error.localizedDescription)"
                    WatchBreadcrumbs.shared.drop("recovery FAILED: \(error.localizedDescription)")
                    return
                }
                guard let session else { return }
                // PHANTOM-RUN ROOT FIX. `start()` sets persistedRunId; `endRun()`
                // clears it. An ABSENT persistedRunId therefore means no run should
                // be active — we ended cleanly (or never started). Any HK session
                // surfacing here in that state is a ZOMBIE from a finished run, and
                // adopting it IS the phantom: a wrist-raise (scenePhase → .active
                // fires recoverActiveSession) resurrects the ended run, flips
                // phase → .running, and re-mirrors zeros to the phone. Kill it
                // instead of adopting. Genuine mid-run crash recovery is unaffected
                // because persistedRunId is still SET in that case (endRun never ran).
                guard UserDefaults.standard.string(forKey: Self.persistedRunIdKey) != nil else {
                    let endedAt = UserDefaults.standard.object(forKey: Self.lastEndedAtKey) as? Double
                    let ago = endedAt.map { Int(Date().timeIntervalSince1970 - $0) } ?? -1
                    WatchBreadcrumbs.shared.drop("recovery REFUSED: no persisted run → zombie (HK state \(session.state.rawValue), ended \(ago)s ago); ending session")
                    if session.state != .ended { session.end() }
                    return
                }
                WatchBreadcrumbs.shared.drop("recovery ACCEPTED: persisted run present → genuine crash recovery (HK state \(session.state.rawValue))")
                let builder = session.associatedWorkoutBuilder()
                session.delegate = self
                builder.delegate = self
                self.session = session
                self.builder = builder
                self.startedAt = session.startDate ?? .now
                if let stored = UserDefaults.standard.string(forKey: Self.persistedRunIdKey),
                   let runId = UUID(uuidString: stored) {
                    self.currentRunId = runId
                }
                if let storedType = UserDefaults.standard.string(forKey: Self.persistedRunTypeKey),
                   let runType = RunType(rawValue: storedType) {
                    self.currentRunType = runType
                }
                self.state = (session.state == .paused) ? .paused : .running
                self.phase = (session.state == .paused) ? .paused : .running
                self.restoreGateState()
                self.startTicker()
                // Re-establish the mirror (legal on any non-ended session).
                Task { try? await session.startMirroringToCompanionDevice() }
            }
        }
        healthStore.recoverActiveWorkoutSession(completion: completion)
    }

    // MARK: - Desk-test sim mirror (display-only)

    /// Enter a display-only run that mirrors the phone's desk simulator — shows
    /// the full in-run UI without starting a HealthKit session.
    func startSimDisplay(runId: UUID, runType: RunType) {
        currentRunId = runId
        currentRunType = runType
        currentRunIsTestData = true
        isSimDisplay = true
        routeTrail = []; routeTrailPoints = []; chartSamples = []
        liveMetrics = .zero
        state = .running
        phase = .running
        WatchBreadcrumbs.shared.drop("sim mirror start (\(runType.rawValue))")
    }

    func ingestSimMetrics(_ m: LiveMetrics) {
        guard isSimDisplay else { return }
        state = m.state
        phase = m.state == .paused ? .paused : .running
        liveMetrics = m
        if m.state == .running {
            chartSamples.append(WatchChartSample(
                hr: (m.currentHeartRate ?? 0) > 0 ? m.currentHeartRate : nil,
                kmh: (m.currentPaceSecPerKm ?? 0) > 0 ? 3600.0 / m.currentPaceSecPerKm! : nil))
            if chartSamples.count > 80 { chartSamples.removeFirst(chartSamples.count - 80) }
        }
    }

    func ingestSimTrail(lats: [Double], lons: [Double], kmh: [Double?], hr: [Double?]) {
        guard isSimDisplay, lats.count == lons.count else { return }
        var pts: [WatchTrailPoint] = []
        for i in lats.indices {
            pts.append(WatchTrailPoint(coord: .init(latitude: lats[i], longitude: lons[i]),
                                       kmh: i < kmh.count ? kmh[i] : nil,
                                       hr: i < hr.count ? hr[i] : nil))
        }
        routeTrailPoints = pts
        routeTrail = pts.map(\.coord)
    }

    func endSimDisplay() {
        guard isSimDisplay else { return }
        isSimDisplay = false
        state = .ended
        phase = .idle
        WatchBreadcrumbs.shared.drop("sim mirror end")
    }

    func pause() {
        guard state == .running else { return }
        session?.pause()
        // delegate flips state to .paused; mirror to phase for the UI.
        phase = .paused
        WatchSession.shared.sendStateEvent(.workoutPaused)
    }

    func resume() {
        guard state == .paused else { return }
        session?.resume()
        phase = .running
        WatchSession.shared.sendStateEvent(.workoutResumed)
    }

    /// End the run. Honours `skipHealthKitWrite`: when set, abandons the
    /// session before `finishWorkout` so nothing lands in HK. Returns the
    /// finalised workout's UUID if we wrote one.
    @discardableResult
    func endRun() async -> UUID? {
        guard let session, let builder, state != .ended, state != .idle else { return nil }
        WatchBreadcrumbs.shared.drop("endRun begin (state \(state.rawValue))")
        if let currentRunId { WatchSession.shared.sendStateEvent(.workoutEnding(runId: currentRunId)) }
        finishedRun = FinishedRun(points: routeTrailPoints, metrics: liveMetrics, at: .now)
        location?.stop()
        location = nil
        ticker?.cancel()
        ticker = nil

        let endDate = Date()
        session.end()

        // Stamp metadata BEFORE finalising. Even if we abandon, harmless.
        let metadata: [String: Any] = [
            HKMetadataKeys.runId: currentRunId?.uuidString ?? "",
            HKMetadataKeys.testData: currentRunIsTestData,
            HKMetadataKeys.createdAt: startedAt ?? endDate,
            HKMetadataKeys.appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0",
        ]
        try? await builder.addMetadata(metadata)

        UserDefaults.standard.removeObject(forKey: Self.persistedRunIdKey)
        UserDefaults.standard.removeObject(forKey: Self.persistedAwaitingGateKey)
        UserDefaults.standard.removeObject(forKey: Self.persistedGateOffsetKey)
        awaitingGate = false
        // Stamp the deliberate end so recoverActiveSession can log how long ago
        // we ended when it refuses to resurrect a zombie (phantom diagnostics).
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastEndedAtKey)
        WatchBreadcrumbs.shared.drop("endRun: cleared persistedRunId — HK session recovery now blocked")

        if skipHealthKitWriteForCurrentRun {
            // Do NOT call finishWorkout. Abandon the builder; nothing is written.
            self.session = nil
            self.builder = nil
            self.routeBuilder = nil
            state = .ended
            phase = .idle
            return nil
        }

        do {
            try await builder.endCollection(at: endDate)
            let workout = try await builder.finishWorkout()
            if let workout, let routeBuilder {
                try? await routeBuilder.finishRoute(with: workout, metadata: nil)
            }
            self.session = nil
            self.builder = nil
            self.routeBuilder = nil
            state = .ended
            // CRITICAL: return the phase machine to .idle, not .ended.
            // Nothing ever transitioned out of .ended, so the run UI was
            // permanently stranded after every run (the navigation
            // binding's source of truth stayed true) — the "wonky UI
            // until force-quit" field bug.
            phase = .idle
            if let uuid = workout?.uuid {
                WatchSession.shared.sendStateEvent(.workoutEnded(healthKitWorkoutUUID: uuid))
            }
            return workout?.uuid
        } catch {
            lastError = error.localizedDescription
            state = .ended
            phase = .idle
            return nil
        }
    }

    // MARK: - 1Hz publisher

    private var skipHealthKitWriteForCurrentRun = false

    private func startTicker() {
        ticker?.cancel()
        ticker = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled, self.state == .running || self.state == .paused {
                self.refreshMetrics()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func refreshMetrics() {
        guard let builder, let startedAt else { return }
        let rawElapsed = builder.elapsedTime  // Apple-managed, excludes paused time
        let rawDistance = quantitySum(.distanceWalkingRunning, unit: .meter())
        let rawEnergy = quantitySum(.activeEnergyBurned, unit: .kilocalorie())
        let hr = quantityRecent(.heartRate, unit: HKUnit(from: "count/min"))
        let rawSteps = quantitySum(.stepCount, unit: .count())
        corralElapsed = rawElapsed
        // Race-relative: everything below the gate press is the queue, not
        // the race. In the corral the run clock stays at zero.
        let elapsed = awaitingGate ? 0 : max(0, rawElapsed - (gateOffset?.elapsed ?? 0))
        let distance = awaitingGate ? 0 : max(0, rawDistance - (gateOffset?.distance ?? 0))
        let energy = awaitingGate ? 0 : max(0, rawEnergy - (gateOffset?.energy ?? 0))
        let steps = awaitingGate ? 0 : max(0, rawSteps - (gateOffset?.steps ?? 0))

        // Rolling 20 s window of (timestamp, distance) for current pace. Was
        // 30 s: a 25 s finishing surge (15 Oct) never showed, the window
        // still held the jog before it. 20 s is as short as the chunky
        // HealthKit distance updates allow without the number flapping.
        let now = Date()
        distanceWindow.append((now, rawDistance))
        let cutoff = now.addingTimeInterval(-20)
        distanceWindow.removeAll { $0.0 < cutoff }
        let currentPace = derivedPace(distanceWindow)

        // Same window technique for cadence — steps per minute over the
        // rolling 30s window so the number is stable but still reactive
        // to changes (a tempo run shows higher cadence within ~30s of
        // the runner picking up).
        stepWindow.append((now, rawSteps))
        stepWindow.removeAll { $0.0 < cutoff }
        let cadence = derivedCadence(stepWindow)

        let avgPace = distance > 0 ? (elapsed / (distance / 1000)) : 0

        // Detect new km splits.
        let kmCount = Int(distance / 1000)
        var split: Split? = nil
        if !awaitingGate, kmCount > lastPublishedSplitKm {
            let kmIndex = lastPublishedSplitKm + 1
            let splitDuration = elapsed - Double(lastPublishedSplitKm) * (avgPace > 0 ? avgPace : 0)
            split = Split(
                kmIndex: kmIndex,
                durationSeconds: max(splitDuration, 0),
                paceSecPerKm: splitDuration > 0 ? splitDuration : avgPace,
                avgHeartRate: hr
            )
            lastPublishedSplitKm = kmIndex
        }

        liveMetrics = LiveMetrics(
            elapsed: elapsed,
            distanceMeters: distance,
            currentPaceSecPerKm: currentPace,
            avgPaceSecPerKm: avgPace,
            currentHeartRate: hr,
            energyKcal: energy,
            cadenceStepsPerMinute: cadence,
            lastSplit: split,
            state: state,
            watchBatteryLevel: Self.batteryLevel(),
            awaitingGate: awaitingGate ? true : nil,
            gateCrossedAt: gateCrossedAt
        )

        // Rolling buffer for the in-run Chart page (~last 80 samples).
        if state == .running, !awaitingGate {
            chartSamples.append(WatchChartSample(
                hr: (hr ?? 0) > 0 ? hr : nil,
                kmh: (currentPace ?? 0) > 0 ? 3600.0 / currentPace! : nil))
            if chartSamples.count > 80 { chartSamples.removeFirst(chartSamples.count - 80) }
        }

        // Push to the iPhone over BOTH channels. Mirroring is the modern
        // path (in-order, system-managed, auto-reconnect); WC sendMessage
        // is the fallback. The phone prefers mirroring and ignores the
        // WC copy while a mirror is live. Best-effort either way; the
        // watch keeps writing to HealthKit independently.
        sendMirror(.metrics(liveMetrics))
        WatchSession.shared.sendLiveMetrics(liveMetrics)

        _ = startedAt  // silence unused for now
    }

    /// Watch battery 0-1 for the phone's run-screen battery row. Monitoring
    /// is enabled lazily on first read; -1 (unknown) maps to nil.
    private static func batteryLevel() -> Double? {
        let device = WKInterfaceDevice.current()
        if !device.isBatteryMonitoringEnabled { device.isBatteryMonitoringEnabled = true }
        let level = device.batteryLevel
        return level >= 0 ? Double(level) : nil
    }

    private func quantitySum(_ id: HKQuantityTypeIdentifier, unit: HKUnit) -> Double {
        guard let builder, let type = HKObjectType.quantityType(forIdentifier: id) else { return 0 }
        return builder.statistics(for: type)?.sumQuantity()?.doubleValue(for: unit) ?? 0
    }

    private func quantityRecent(_ id: HKQuantityTypeIdentifier, unit: HKUnit) -> Double? {
        guard let builder, let type = HKObjectType.quantityType(forIdentifier: id) else { return nil }
        return builder.statistics(for: type)?.mostRecentQuantity()?.doubleValue(for: unit)
    }

    private func derivedPace(_ window: [(Date, Double)]) -> Double? {
        guard let first = window.first, let last = window.last else { return nil }
        let dt = last.0.timeIntervalSince(first.0)
        let dd = last.1 - first.1
        guard dt > 5, dd > 5 else { return nil }  // need at least a few seconds of motion
        let kmPerSec = (dd / 1000) / dt
        guard kmPerSec > 0 else { return nil }
        return 1 / kmPerSec  // sec per km
    }

    private func derivedCadence(_ window: [(Date, Double)]) -> Double? {
        guard let first = window.first, let last = window.last else { return nil }
        let dt = last.0.timeIntervalSince(first.0)
        let ds = last.1 - first.1
        // Need a few seconds and at least a handful of steps to get a
        // stable reading — otherwise the very first ticks would emit
        // nonsense (3000 SPM, 0 SPM, etc.).
        guard dt > 5, ds >= 4 else { return nil }
        return ds / dt * 60
    }
}

// MARK: - HKWorkoutSessionDelegate

extension WorkoutSessionHost: @preconcurrency HKWorkoutSessionDelegate {
    nonisolated func workoutSession(
        _ workoutSession: HKWorkoutSession,
        didReceiveDataFromRemoteWorkoutSession data: [Data]
    ) {
        Task { @MainActor in
            let decoder = JSONDecoder()
            for d in data {
                guard let payload = try? decoder.decode(MirrorPayload.self, from: d) else { continue }
                if case .identityRequest = payload { self.resendIdentityIfRunning() }
            }
        }
    }

    nonisolated func workoutSession(
        _ workoutSession: HKWorkoutSession,
        didChangeTo toState: HKWorkoutSessionState,
        from fromState: HKWorkoutSessionState,
        date: Date
    ) {
        Task { @MainActor in
            // Forensics: phone-initiated sessions were observed dying
            // seconds after start with no visible reason. Record every
            // transition (1=notStarted 2=running 3=ended 4=paused
            // 5=prepared 6=stopped).
            WatchBreadcrumbs.shared.drop("HK \(fromState.rawValue)→\(toState.rawValue)")
            switch toState {
            case .notStarted, .prepared:
                self.state = .idle
                // Don't downgrade phase here — preparing / countingDown
                // run BEFORE the HK session actually starts.
            case .running:
                self.state = .running
                self.phase = .running
            case .paused:
                self.state = .paused
                self.phase = .paused
            case .stopped:
                // The PHONE stopped the activity (mirrored session
                // stopActivity). Per Apple's multi-device pattern, the
                // WATCH owns finishing: end collection, save the workout,
                // end the session. endRun() does all of it and returns
                // the phase machine to .idle. (Without this, a phone-side
                // End left the session un-finalised — run lost.)
                if self.state == .running || self.state == .paused {
                    Task { _ = await self.endRun() }
                }
            case .ended:
                self.state = .ended
                // .idle, not .ended — .ended had no exit transition and
                // stranded the root UI switch.
                if self.phase != .idle { self.phase = .idle }
            @unknown default: break
            }
        }
    }

    nonisolated func workoutSession(_ workoutSession: HKWorkoutSession, didFailWithError error: Error) {
        let detail = "\(error)"  // full NSError incl. domain/code, not just the message
        Task { @MainActor in
            self.lastError = error.localizedDescription
            WatchBreadcrumbs.shared.drop("HK FAILED: \(detail)")
        }
    }
}

// MARK: - HKLiveWorkoutBuilderDelegate

extension WorkoutSessionHost: @preconcurrency HKLiveWorkoutBuilderDelegate {
    nonisolated func workoutBuilder(_ workoutBuilder: HKLiveWorkoutBuilder, didCollectDataOf collectedTypes: Set<HKSampleType>) {
        let identifiers = collectedTypes.compactMap { ($0 as? HKQuantityType)?.identifier }
        Task { @MainActor in
            self.lastSampleEventAt = .now
            self.lastCollectedTypeShortNames = identifiers.map { Self.shortName(for: $0) }
            for id in identifiers {
                self.samplesPerType[Self.shortName(for: id), default: 0] += 1
            }
            // Pull a fresh snapshot — Apple's recommended pattern is to
            // refresh on the data event, not just on a timer.
            self.refreshMetrics()
        }
    }

    nonisolated func workoutBuilderDidCollectEvent(_ workoutBuilder: HKLiveWorkoutBuilder) {
        // Auto-pause / lap markers — ignore in §1.1.
    }
}

// MARK: - Diagnostics helpers

extension WorkoutSessionHost {
    fileprivate static let typesToCollect: [HKQuantityTypeIdentifier] = [
        .heartRate,
        .distanceWalkingRunning,
        .activeEnergyBurned,
        .stepCount,
    ]

    fileprivate static func shortName(for identifier: String) -> String {
        let prefix = "HKQuantityTypeIdentifier"
        if identifier.hasPrefix(prefix) {
            return String(identifier.dropFirst(prefix.count))
        }
        return identifier
    }

    fileprivate func snapshotAuthStatus(for ids: [HKQuantityTypeIdentifier]) -> [String: String] {
        var out: [String: String] = [:]
        for id in ids {
            guard let type = HKObjectType.quantityType(forIdentifier: id) else { continue }
            let status = healthStore.authorizationStatus(for: type)
            out[Self.shortName(for: id.rawValue)] = Self.describe(status)
        }
        out["WorkoutType"] = Self.describe(healthStore.authorizationStatus(for: HKObjectType.workoutType()))
        return out
    }

    fileprivate static func describe(_ status: HKAuthorizationStatus) -> String {
        switch status {
        case .notDetermined: return "notDetermined"
        case .sharingDenied: return "sharingDenied"
        case .sharingAuthorized: return "sharingAuthorized"
        @unknown default: return "unknown"
        }
    }
}

// MARK: - LiveMetrics convenience

private extension LiveMetrics {
    static let zero = LiveMetrics(
        elapsed: 0,
        distanceMeters: 0,
        currentPaceSecPerKm: nil,
        avgPaceSecPerKm: 0,
        currentHeartRate: nil,
        energyKcal: 0,
        lastSplit: nil,
        state: .idle
    )
}

/// Errors thrown by the watch-side workout host's start path.
enum WorkoutHostError: Error, LocalizedError {
    case alreadyActive
    case healthKitNotAuthorized

    var errorDescription: String? {
        switch self {
        case .alreadyActive:
            return "A workout is already active."
        case .healthKitNotAuthorized:
            return "Health access not granted. Open AARC on the watch and tap Allow Health, then start again."
        }
    }
}

/// Resumes a continuation once, whichever of two racers gets there first.
private final class MirrorOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var cont: CheckedContinuation<String, Never>?
    init(_ cont: CheckedContinuation<String, Never>) { self.cont = cont }
    func resume(_ value: String) {
        lock.lock(); let c = cont; cont = nil; lock.unlock()
        c?.resume(returning: value)
    }
}
