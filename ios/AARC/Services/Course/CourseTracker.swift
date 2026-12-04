import CoreLocation
import Foundation
import AARCKit

/// Where he is on the organiser's course, for the Actual race only (founder,
/// 4 Dec 2026: "the mapped km points are the truth, we should use them as the
/// km announcements rather than rely on apple watch gps"). The watch read
/// 600 m long by the end of Tianjin, so every kilometre call came early.
///
/// The watch stays the tracker. This keeps one number, the gap between the
/// watch's distance and the course position of the latest good GPS fix, and
/// the phone's engines are handed watch distance plus that gap. No fix, a fix
/// off the route, or no course file: the gap holds and the watch carries on.
@MainActor
final class CourseTracker {
    static let shared = CourseTracker()

    static let enabledKey = "course.kmFromCourse"
    var enabled: Bool {
        get { UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: Self.enabledKey) }
    }

    private(set) var line: CourseLine?
    /// Course metres minus watch metres, smoothed.
    private(set) var offset: Double = 0
    private(set) var lastCourseMeters: Double = 0
    private(set) var fixes = 0
    private var lastWatchMeters: Double = 0
    private var loggedOffset: Double = 0
    private var loggedKm = -1
    private var rejected = 0

    var isTracking: Bool { line != nil }

    func runStarted(raceMode: RaceMode) {
        reset()
        guard enabled, let id = raceMode.courseId, let l = CourseLine.bundled(id) else {
            line = nil
            return
        }
        line = l
        RunEventLog.shared.record("course.track", "\(l.id): \(l.points.count) points, km calls follow the course line")
    }

    func runEnded() { line = nil; reset() }

    private func reset() {
        offset = 0; lastCourseMeters = 0; lastWatchMeters = 0
        loggedOffset = 0; loggedKm = -1; fixes = 0; rejected = 0
    }

    /// A phone GPS fix (WGS-84), already filtered to 30 m accuracy.
    func consider(_ loc: CLLocation) {
        // Ticks must be flowing past the gate: in the corral the watch reads zero.
        guard let line, !LiveMetricsConsumer.shared.awaitingGate, lastWatchMeters > 0 else { return }
        let g = ChinaCoordinateTransform.displayCoordinate(loc.coordinate)
        let expected = lastWatchMeters + offset
        // Until the first few fixes agree, look wider: the gate tap can be late.
        let window: Double = fixes < 5 ? 900 : 450
        guard let s = line.snap(lat: g.latitude, lon: g.longitude, expected: expected, window: window),
              s.offLine <= 120 else {
            rejected += 1
            return
        }
        let raw = s.meters - lastWatchMeters
        // The watch drifts a metre or two per hundred; a jump is a bad snap.
        guard abs(raw - offset) <= (fixes < 5 ? 900 : 250) else { rejected += 1; return }
        offset += (raw - offset) * (fixes < 5 ? 0.5 : 0.2)
        offset = max(-2500, min(1000, offset))
        fixes += 1
    }

    /// The tick the engines see: course position in place of watch distance.
    func apply(to m: LiveMetrics) -> LiveMetrics {
        guard line != nil, m.awaitingGate != true else { return m }
        lastWatchMeters = m.distanceMeters
        // Never backwards: a milestone must not fire twice.
        let course = max(lastCourseMeters, max(0, m.distanceMeters + offset))
        lastCourseMeters = course
        let km = Int(course / 1000)
        if abs(offset - loggedOffset) >= 50 || km != loggedKm {
            loggedOffset = offset; loggedKm = km
            RunEventLog.shared.record("course.pos", String(format: "course %.0f m, watch %.0f m, gap %+.0f m, %d fixes, %d rejected",
                                                           course, m.distanceMeters, offset, fixes, rejected))
        }
        guard abs(course - m.distanceMeters) >= 1 else { return m }
        return LiveMetrics(
            elapsed: m.elapsed,
            distanceMeters: course,
            currentPaceSecPerKm: m.currentPaceSecPerKm,
            avgPaceSecPerKm: m.avgPaceSecPerKm,
            currentHeartRate: m.currentHeartRate,
            energyKcal: m.energyKcal,
            cadenceStepsPerMinute: m.cadenceStepsPerMinute,
            lastSplit: m.lastSplit,
            state: m.state,
            watchBatteryLevel: m.watchBatteryLevel,
            awaitingGate: m.awaitingGate,
            gateCrossedAt: m.gateCrossedAt
        )
    }
}
