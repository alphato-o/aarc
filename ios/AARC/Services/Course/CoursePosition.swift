import Foundation

/// Course position from two imperfect inputs: phone GPS fixes snapped to the
/// course line (true, but sparse) and watch distance (dense, but it reads long
/// and its HealthKit feed freezes for a minute or two, then jumps: Tianjin,
/// 25 Oct 2026, kilometre calls 800 m late). The latest good fix is the
/// anchor; watch distance only fills in between fixes, at no more than a
/// running speed, so a catch-up jump cannot push the position ahead of him.
struct CoursePosition {
    let line: CourseLine

    /// What the engines see. Never goes backwards: a milestone must not fire twice.
    private(set) var meters: Double = 0
    private(set) var fixes = 0
    private(set) var rejected = 0
    /// Working estimate: carried forward by the watch, corrected by each fix.
    private var estimate: Double = 0
    private var lastWatch: Double?
    private var lastTick: Date?
    /// Watch metres not yet applied, and how many the clock allows.
    private var backlog: Double = 0
    private var budget: Double = 0
    private var missesInARow = 0
    /// Direction of travel, from the last two fixes at least 25 m apart.
    private var heading: (east: Double, north: Double)?
    private var headingRef: (lat: Double, lon: Double)?

    /// Faster than he runs, slower than a watch catch-up jump.
    static let maxSpeed = 4.5

    init(line: CourseLine) { self.line = line }

    /// A GCJ-02 fix. Returns false when it is off the route or implausible.
    @discardableResult
    mutating func fix(lat: Double, lon: Double, at: Date) -> Bool {
        // Early on the gate tap can be late; after a run of misses the
        // estimate itself may be wrong, so look wider to find him again.
        let wide = fixes < 5 || missesInARow >= 8
        let reach: Double = missesInARow >= 20 ? 2_000 : (wide ? 900 : 450)
        let all = line.candidates(lat: lat, lon: lon, expected: estimate, window: reach)
        // A road run both ways puts two stretches of course metres apart on
        // the ground, and position alone cannot tell them apart (a watch
        // freeze through a U-turn once walked the estimate back down the way
        // out). Direction of travel can: drop the stretches he is running against.
        updateHeading(lat: lat, lon: lon)
        var pool = all
        if let h = heading {
            let with = all.filter { $0.east * h.east + $0.north * h.north > 0 }
            if !with.isEmpty { pool = with }
        }
        guard let s = pool.min(by: { abs($0.meters - estimate) < abs($1.meters - estimate) }),
              s.offLine <= 120, abs(s.meters - estimate) <= (wide ? reach : 250) else {
            rejected += 1; missesInARow += 1
            return false
        }
        // The fix accounts for everything run so far, including any distance
        // the watch has not reported yet.
        estimate = s.meters
        backlog = 0; budget = 0
        fixes += 1; missesInARow = 0
        meters = max(meters, estimate)
        return true
    }

    private mutating func updateHeading(lat: Double, lon: Double) {
        guard let ref = headingRef else { headingRef = (lat, lon); return }
        let north = (lat - ref.lat) * 111_320.0, east = (lon - ref.lon) * 111_320.0 * cos(lat * .pi / 180)
        let d = (north * north + east * east).squareRoot()
        guard d >= 25 else { return }   // too short a step to trust over GPS noise
        heading = (east / d, north / d)
        headingRef = (lat, lon)
    }

    /// A watch tick. Returns the course position the engines should see.
    @discardableResult
    mutating func tick(watchMeters w: Double, at: Date) -> Double {
        if let lw = lastWatch, let lt = lastTick {
            backlog += max(0, w - lw)
            budget = min(budget + Self.maxSpeed * max(0, at.timeIntervalSince(lt)), 3_000)
            let step = min(backlog, budget)
            estimate += step; backlog -= step; budget -= step
        } else {
            estimate = max(estimate, w)
        }
        lastWatch = w; lastTick = at
        estimate = min(estimate, line.totalM + 400)
        meters = max(meters, estimate)
        return meters
    }
}
