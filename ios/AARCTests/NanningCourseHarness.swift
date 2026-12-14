import Foundation
import Testing
@testable import AARC

/// The Nanning half (20 Dec 2026). Its one U-turn, on Fengling South Road, is
/// placed by closing the measured roads against 21.0975 km, so the real cone
/// may stand 150 to 200 m either side of the line's. Shenzhen (6 Dec) called
/// seven kilometres 300 m early after a misplaced turn: here the position
/// must be back on the line within a few hundred metres of the turn.
struct NanningCourseHarness {
    private func line() throws -> CourseLine {
        try #require(CourseLine.bundled("nanning2026"))
    }

    private func coordinate(_ l: CourseLine, at m: Double) -> (lat: Double, lon: Double) {
        let i = max(1, l.points.firstIndex { $0.m >= m } ?? l.points.count - 1)
        let a = l.points[i - 1], b = l.points[i]
        let t = b.m > a.m ? (m - a.m) / (b.m - a.m) : 0
        return (a.lat + t * (b.lat - a.lat), a.lon + t * (b.lon - a.lon))
    }

    @Test func bundledCourseIsAHalfMarathon() throws {
        let l = try line()
        #expect(l.totalM == 21_097)
        #expect(l.points.first?.m == 0)
        #expect(l.points.last?.m == 21_097)
        #expect(zip(l.points, l.points.dropFirst()).allSatisfy { $0.m <= $1.m })
        // No gap a GPS fix could fall through.
        #expect(zip(l.points, l.points.dropFirst()).allSatisfy { $1.m - $0.m <= 61 })
    }

    /// `shift` > 0: the real cone is that far beyond the line's turn (he runs
    /// off the end of the line and back). `shift` < 0: he turns that far short.
    /// Returns the error against the line 400 m and 900 m after his real turn.
    private func turnError(shift: Double) throws -> (at400: Double, at900: Double, kmCalls: [Int]) {
        let l = try line()
        let turn = 10_835.0
        var pos = CoursePosition(line: l)
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let speed = 2.6, mLat = 111_320.0
        var lastFix = -100.0, t = 0.0, calls: [Int] = [], lastKm = 0
        var at400 = Double.nan, at900 = Double.nan
        let realTurn = turn + shift                    // run distance at which he turns
        while true {
            let run = speed * t                        // metres he has actually run
            // Where he is on the ground, as a line metre (or beyond the line's end).
            let ground: (lat: Double, lon: Double)
            let lineM: Double
            if run <= realTurn {
                if run <= turn { ground = coordinate(l, at: run); lineM = run }
                else {                                 // past the line's turn, still heading east
                    let c = coordinate(l, at: turn)
                    ground = (c.lat, c.lon + (run - turn) / (mLat * cos(c.lat * .pi / 180))); lineM = turn
                }
            } else {
                let back = run - realTurn              // metres run since his real turn
                let m = turn - shift + back            // the return leg mirrors the way out
                if m < turn {                          // still east of the line's turn, heading west
                    let c = coordinate(l, at: turn)
                    ground = (c.lat, c.lon + (turn - m) / (mLat * cos(c.lat * .pi / 180))); lineM = turn
                } else { ground = coordinate(l, at: m); lineM = m }
            }
            if lineM >= 12_400 { break }
            if run - lastFix >= 20 {
                lastFix = run
                pos.fix(lat: ground.lat, lon: ground.lon, at: t0.addingTimeInterval(t))
            }
            let est = pos.tick(watchMeters: run * 1.012, at: t0.addingTimeInterval(t))
            let km = Int(est / 1000)
            if km > lastKm { lastKm = km; calls.append(km) }
            let since = run - realTurn
            if at400.isNaN, since >= 400 { at400 = est - lineM }
            if at900.isNaN, since >= 900 { at900 = est - lineM }
            t += 1
        }
        return (at400, at900, calls)
    }

    @Test func conePlacedWhereTheLineSaysIsExact() throws {
        let r = try turnError(shift: 0)
        #expect(abs(r.at400) < 60 && abs(r.at900) < 45)
        #expect(r.kmCalls == Array(1...12))
    }

    @Test func coneBeyondTheLineResyncsOnTheWayBack() throws {
        for shift in [80.0, 150, 200] {
            let r = try turnError(shift: shift)
            #expect(abs(r.at900) < 45, "cone \(Int(shift)) m beyond: \(Int(r.at900)) m off at 900 m after the turn")
            #expect(r.kmCalls == Array(1...12))
        }
    }

    @Test func coneShortOfTheLineResyncsOnTheWayBack() throws {
        for shift in [-80.0, -150, -200] {
            let r = try turnError(shift: shift)
            #expect(abs(r.at400) < 60, "cone \(Int(-shift)) m short: \(Int(r.at400)) m off at 400 m after the turn")
            #expect(abs(r.at900) < 45)
            #expect(r.kmCalls == Array(1...12))
        }
    }
}
