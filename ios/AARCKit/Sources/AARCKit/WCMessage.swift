import Foundation

/// Messages exchanged between watchOS and iOS via WatchConnectivity.
/// Encoded with `JSONEncoder` and shipped through `WCSession.sendMessageData` (live)
/// or `transferUserInfo` (queued, guaranteed).
public enum WCMessage: Codable, Sendable {
    // Phone → Watch
    /// Phone is initiating a run. Watch should skip the preparing phase
    /// because the phone already has a script ready and stored locally.
    /// `waitForGate` (race day): start the session now but hold the race clock
    /// until the runner presses "crossed the gate" on the watch. Optional so an
    /// older build on either side still decodes the message.
    case startWorkout(runId: UUID, runType: RunType, personalityId: String, waitForGate: Bool? = nil)
    /// Phone-side "I crossed the gate" button (a backup for the wrist one).
    case markGate(runId: UUID)
    /// Phone gave up waiting for the watch and fell back to phone-only.
    /// If the watch is still pending/counting down this runId, abandon
    /// it; if it just started it, end + discard — never double-track.
    case cancelStart(runId: UUID)
    /// Phone finished generating a script for a watch-initiated request.
    case scriptReady(scriptId: String)
    /// Phone failed to generate a script. The watch should surface the
    /// reason and let the user retry or proceed without a coach.
    case scriptFailed(reason: String)
    case endWorkout
    case hapticCue(kind: HapticCueKind)
    case companionMessageDispatched(messageId: UUID)
    case hello(text: String)
    /// The coach line currently on screen, mirrored to the watch so the runner
    /// can read + heart it without the phone. Empty text clears it.
    case coachLine(id: UUID, text: String, who: String)
    /// Desk-test simulator: the phone is driving a synthetic run and wants the
    /// watch to MIRROR it (display-only — no HealthKit), so the watch UI/UX can
    /// be checked at a desk. Metrics arrive via `liveMetrics`, the trail via
    /// `simTrail`, and it ends with `simEnd`.
    case simStart(runId: UUID, runType: RunType)
    case simEnd
    /// Synthetic trail for the sim map (display-space coords + per-point speed/HR).
    case simTrail(lats: [Double], lons: [Double], kmh: [Double?], hr: [Double?])

    // Watch → Phone
    /// Watch received + accepted a startWorkout command and is counting
    /// down. Early ACK so the phone knows the handover landed within ~1s
    /// instead of waiting for the HK session to actually start.
    case startAck(runId: UUID)
    /// Watch received a startWorkout but can't act on it (already
    /// running, HealthKit denied, stale command…). Lets the phone fall
    /// back immediately instead of waiting out a timeout.
    case startDeclined(runId: UUID, reason: String)
    /// Watch user tapped Start. Phone should generate a script for this
    /// run and reply with .scriptReady or .scriptFailed.
    case prepareWorkout(runId: UUID, runType: RunType, personalityId: String)
    case workoutStarted(runId: UUID, startedAt: Date)
    /// The runner pressed "crossed the gate": the race clock starts here.
    case gateCrossed(runId: UUID, at: Date)
    case workoutPaused
    case workoutResumed
    /// The runner pressed End on the watch. Sent at the tap, before HealthKit
    /// saves, so the phone ends at once; `workoutEnded` follows with the UUID.
    case workoutEnding(runId: UUID)
    case workoutEnded(healthKitWorkoutUUID: UUID)
    case liveMetrics(LiveMetrics)
    /// Runner hearted the current coach line from the watch. Carries text+who
    /// so the phone can record the like without a lookup.
    case heartLine(id: UUID, text: String, who: String)
    /// Phone → watch: the Control Room mic is open (true) or closed (false),
    /// so the watch can show its Send button.
    case talkbackState(listening: Bool)
    /// Watch → phone: the Send (or Scrap) tap. Plan B when the phone misses
    /// the spoken stop phrase (founder, 2026-10-17).
    case talkbackSend(cancel: Bool)
}

public enum HapticCueKind: String, Codable, Sendable {
    case kmMilestone
    case pacingWarning
    case fuelingReminder
    case hydrationReminder
}
