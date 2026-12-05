import Foundation

/// The organiser's course as a line: (lon, lat, official metres) samples in
/// GCJ-02. Pure geometry, so the harness can ride it without a run.
struct CourseLine: Sendable {
    struct Point: Sendable { let lon: Double; let lat: Double; let m: Double }
    /// `east`/`north`: unit vector of the course's direction of travel there.
    struct Snap: Sendable, Equatable { let meters: Double; let offLine: Double; var east = 0.0; var north = 0.0 }

    let id: String
    let totalM: Double
    let points: [Point]

    private struct File: Decodable {
        let id: String
        let totalM: Double
        let polyline: [[Double]]
    }

    init?(data: Data) {
        guard let f = try? JSONDecoder().decode(File.self, from: data) else { return nil }
        let pts = f.polyline.compactMap { $0.count >= 3 ? Point(lon: $0[0], lat: $0[1], m: $0[2]) : nil }
        guard pts.count >= 2 else { return nil }
        id = f.id; totalM = f.totalM; points = pts
    }

    static func bundled(_ id: String) -> CourseLine? {
        guard let url = Bundle.main.url(forResource: "course-\(id)", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return nil }
        return CourseLine(data: data)
    }

    /// The point of the line nearest a GCJ-02 fix, searching only the stretch
    /// of course within `window` metres of where he is expected to be: the
    /// out-and-back legs share a road, and only the expectation tells the two
    /// directions apart. Of the near-equal matches the one closest to the
    /// expectation wins.
    func snap(lat: Double, lon: Double, expected: Double, window: Double) -> Snap? {
        candidates(lat: lat, lon: lon, expected: expected, window: window)
            .min { abs($0.meters - expected) < abs($1.meters - expected) }
    }

    /// Every stretch of course the fix could be on: one per direction on an
    /// out-and-back road.
    func candidates(lat: Double, lon: Double, expected: Double, window: Double) -> [Snap] {
        let mPerLat = 111_320.0, mPerLon = 111_320.0 * cos(lat * .pi / 180)
        var hits: [Snap] = []
        for i in 0..<(points.count - 1) {
            let a = points[i], b = points[i + 1]
            if b.m < expected - window || a.m > expected + window { continue }
            let ux = (b.lon - a.lon) * mPerLon, uy = (b.lat - a.lat) * mPerLat
            let px = (lon - a.lon) * mPerLon, py = (lat - a.lat) * mPerLat
            let len2 = ux * ux + uy * uy
            let t = len2 > 0 ? max(0, min(1, (px * ux + py * uy) / len2)) : 0
            let dx = px - t * ux, dy = py - t * uy
            let len = len2.squareRoot()
            hits.append(Snap(meters: a.m + t * (b.m - a.m), offLine: (dx * dx + dy * dy).squareRoot(),
                             east: len > 0 ? ux / len : 0, north: len > 0 ? uy / len : 0))
        }
        guard let best = hits.map(\.offLine).min() else { return [] }
        return hits.filter { $0.offLine <= best + 30 }
    }
}
