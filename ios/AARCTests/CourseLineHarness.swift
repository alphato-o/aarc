import Foundation
import Testing
@testable import AARC

/// The course line the Actual race reads its kilometres from.
struct CourseLineHarness {
    private func line() throws -> CourseLine {
        let url = try #require(Bundle.main.url(forResource: "course-shenzhen2026", withExtension: "json"))
        return try #require(CourseLine(data: Data(contentsOf: url)))
    }

    @Test func bundledCourseIsAMarathon() throws {
        let l = try line()
        #expect(l.totalM == 42_195)
        #expect(l.points.last?.m == 42_195)
        #expect(zip(l.points, l.points.dropFirst()).allSatisfy { $0.m <= $1.m })
    }

    /// Wanghai Road is run both ways: the same spot is km 16 going out and
    /// km 19 coming back. Only the expectation tells them apart.
    @Test func outAndBackResolvesByExpectation() throws {
        let l = try line()
        let p = try #require(l.points.first { $0.m >= 16_000 })
        let out = try #require(l.snap(lat: p.lat, lon: p.lon, expected: 16_050, window: 450))
        #expect(abs(out.meters - p.m) < 30)
        let back = try #require(l.snap(lat: p.lat, lon: p.lon, expected: 19_050, window: 450))
        #expect(back.meters > 18_500 && back.meters < 19_500)
        #expect(back.offLine < 40)
    }

    @Test func aFixFarFromTheRouteIsOffLine() throws {
        let l = try line()
        let s = l.snap(lat: 22.60, lon: 114.00, expected: 10_000, window: 450)
        #expect((s?.offLine ?? 1_000) > 120)
    }
}
