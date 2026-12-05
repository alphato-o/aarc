import CoreLocation
import Foundation
import AARCKit

/// Where he is on the organiser's course, for the Actual race only (founder,
/// 4 Dec 2026: "the mapped km points are the truth, we should use them as the
/// km announcements rather than rely on apple watch gps"). The watch stays the
/// tracker; `CoursePosition` turns its distance and the phone's GPS fixes into
/// a position along the course, and the phone's engines are handed that. No
/// course file or no fix yet: the watch distance passes through unchanged.
@MainActor
final class CourseTracker {
    static let shared = CourseTracker()

    static let enabledKey = "course.kmFromCourse"
    var enabled: Bool {
        get { UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: Self.enabledKey) }
    }

    private(set) var position: CoursePosition?
    private var loggedGap: Double = 0
    private var loggedKm = -1

    var isTracking: Bool { position != nil }

    func runStarted(raceMode: RaceMode) {
        reset()
        guard enabled, let id = raceMode.courseId, let l = CourseLine.bundled(id) else { return }
        position = CoursePosition(line: l)
        RunEventLog.shared.record("course.track", "\(l.id): \(l.points.count) points, km calls follow the course line")
    }

    func runEnded() { reset() }

    private func reset() { position = nil; loggedGap = 0; loggedKm = -1 }

    /// A phone GPS fix (WGS-84), already filtered to 30 m accuracy.
    func consider(_ loc: CLLocation) {
        // Ticks must be flowing past the gate: in the corral the watch reads zero.
        guard position != nil, !LiveMetricsConsumer.shared.awaitingGate,
              (LiveMetricsConsumer.shared.latest?.distanceMeters ?? 0) > 0 else { return }
        let g = ChinaCoordinateTransform.displayCoordinate(loc.coordinate)
        position?.fix(lat: g.latitude, lon: g.longitude, at: Date())
    }

    /// The tick the engines see: course position in place of watch distance.
    func apply(to m: LiveMetrics) -> LiveMetrics {
        guard position != nil, m.awaitingGate != true else { return m }
        let course = position?.tick(watchMeters: m.distanceMeters, at: Date()) ?? m.distanceMeters
        let km = Int(course / 1000), gap = course - m.distanceMeters
        if abs(gap - loggedGap) >= 50 || km != loggedKm {
            loggedGap = gap; loggedKm = km
            RunEventLog.shared.record("course.pos", String(format: "course %.0f m, watch %.0f m, gap %+.0f m, %d fixes, %d rejected",
                                                           course, m.distanceMeters, gap, position?.fixes ?? 0, position?.rejected ?? 0))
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
