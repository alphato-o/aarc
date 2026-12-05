import Foundation
import Testing
@testable import AARC

/// A whole Shenzhen race through `CoursePosition` with the faults seen on real
/// runs: a watch that reads long, a watch feed that freezes and then jumps
/// (Tianjin: 800 m late), noisy GPS, and a stretch with no GPS at all.
struct CoursePositionHarness {
    private func line() throws -> CourseLine {
        let url = try #require(Bundle.main.url(forResource: "course-shenzhen2026", withExtension: "json"))
        return try #require(CourseLine(data: Data(contentsOf: url)))
    }

    private func coordinate(_ l: CourseLine, at m: Double) -> (lat: Double, lon: Double) {
        let i = max(1, l.points.firstIndex { $0.m >= m } ?? l.points.count - 1)
        let a = l.points[i - 1], b = l.points[i]
        let t = b.m > a.m ? (m - a.m) / (b.m - a.m) : 0
        return (a.lat + t * (b.lat - a.lat), a.lon + t * (b.lon - a.lon))
    }

    // `worst` allows 130 m: for about 30 s after a U-turn the position trails
    // until the direction of travel is known again. No kilometre mark is that
    // close to a turn, and `worstKmCall` holds every call to 45 m.
    private struct Result { var worst = 0.0; var worstAt = 0.0; var worstErr = 0.0; var worstKmCall = 0.0; var kmCalls = 0; var rejected = 0; var finalError = 0.0 }

    /// `freezes`: (start second, length) windows where the watch number stands still.
    /// `gpsOut`: seconds with no usable fix.
    private func race(freezes: [(Double, Double)], gpsOut: ClosedRange<Double>? = nil, watchScale: Double = 1.012) throws -> Result {
        let l = try line()
        var pos = CoursePosition(line: l)
        var seed: UInt64 = 42
        func noise() -> Double {   // about ±8 m
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return (Double(seed >> 33) / Double(1 << 31) - 0.5) * 16
        }
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let speed = 2.8
        var r = Result()
        var shownWatch = 0.0, lastFixTrue = -100.0, lastKm = 0
        var t = 0.0
        while speed * t < l.totalM {
            let truth = speed * t
            let frozen = freezes.contains { t >= $0.0 && t < $0.0 + $0.1 }
            if !frozen { shownWatch = truth * watchScale }
            let dark = gpsOut?.contains(t) ?? false
            if !dark, truth - lastFixTrue >= 20 {     // distanceFilter 20 m
                lastFixTrue = truth
                let c = coordinate(l, at: truth)
                let mLat = 111_320.0, mLon = 111_320.0 * cos(c.lat * .pi / 180)
                pos.fix(lat: c.lat + noise() / mLat, lon: c.lon + noise() / mLon, at: t0.addingTimeInterval(t))
            }
            let est = pos.tick(watchMeters: shownWatch, at: t0.addingTimeInterval(t))
            let err = est - truth
            if !dark, abs(err) > r.worst { r.worst = abs(err); r.worstAt = truth; r.worstErr = err }
            let km = Int(est / 1000)
            if km > lastKm {
                lastKm = km; r.kmCalls += 1
                if !dark { r.worstKmCall = max(r.worstKmCall, abs(truth - Double(km) * 1000)) }
            }
            r.finalError = err
            t += 1
        }
        r.rejected = pos.rejected
        return r
    }

    @Test func aCleanRaceCallsEveryKilometreOnTheLine() throws {
        let r = try race(freezes: [])
        #expect(r.kmCalls == 42)
        #expect(r.worstKmCall < 45)
        #expect(r.worst < 130)
    }

    /// Four freezes, the longest five minutes (840 m), each ending in a jump.
    @Test func watchFreezesAndJumpsDoNotMoveTheCalls() throws {
        let r = try race(freezes: [(900, 120), (2_600, 300), (6_000, 90), (11_000, 240)])
        #expect(r.kmCalls == 42)
        #expect(r.worstKmCall < 45)
        #expect(r.worst < 130)
        #expect(abs(r.finalError) < 45)
    }

    /// Six minutes with no GPS (an underpass, a dead phone radio): the watch
    /// carries the position, and the first fix afterwards pulls it true again.
    @Test func gpsOutageIsBridgedByTheWatch() throws {
        let r = try race(freezes: [(2_600, 300)], gpsOut: 5_000...5_360)
        #expect(r.kmCalls == 42)
        #expect(r.worst < 130)
        #expect(abs(r.finalError) < 45)
    }

    /// GPS gone while the watch is frozen, then both return.
    @Test func gpsOutageDuringAFreezeRecovers() throws {
        let r = try race(freezes: [(5_000, 200)], gpsOut: 4_950...5_250)
        #expect(r.kmCalls == 42)
        #expect(abs(r.finalError) < 45)
        #expect(r.worst < 130)
    }

    /// The watch freezes through each U-turn, where the two directions of the
    /// road are only metres apart: the position must not latch onto the way out.
    @Test func aFreezeThroughEachTurnaroundKeepsDirection() throws {
        let r = try race(freezes: [(6_200, 200), (8_900, 200), (13_000, 200)])
        #expect(r.kmCalls == 42)
        #expect(r.worstKmCall < 45)
        #expect(r.worst < 130)
        #expect(abs(r.finalError) < 45)
    }
}
