import Foundation
import Testing
@testable import AARC
import AARCKit

/// The watch sends each tick over two channels; the phone takes the newer.
@MainActor
struct WatchLinkHarness {
    private func tick(_ elapsed: Double, state: WorkoutState = .running, corral: Bool? = nil) -> LiveMetrics {
        LiveMetrics(elapsed: elapsed, distanceMeters: elapsed * 3, currentPaceSecPerKm: 333, avgPaceSecPerKm: 333,
                    currentHeartRate: 150, energyKcal: 0, cadenceStepsPerMinute: 170, lastSplit: nil, state: state,
                    watchBatteryLevel: 0.8, awaitingGate: corral, gateCrossedAt: nil)
    }

    @Test func aNewerTickIsAheadAndAnOlderOneIsBehind() {
        let c = LiveMetricsConsumer.shared
        let saved = c.latest
        defer { c.latest = saved }
        c.latest = tick(600)
        #expect(c.isAhead(tick(640)))
        #expect(!c.isAhead(tick(600)))        // the same tick on the other channel
        #expect(c.isBehind(tick(470)))        // a mirror replay two minutes late
        #expect(c.isBehind(tick(600)))        // already delivered: not ingested twice
        #expect(!c.isBehind(tick(601)))
    }

    @Test func orderIsOnlyJudgedBetweenRunningTicksOfTheSamePhase() {
        let c = LiveMetricsConsumer.shared
        let saved = c.latest
        defer { c.latest = saved }
        c.latest = tick(600, state: .ended)   // last run's final tick
        #expect(!c.isBehind(tick(3)))         // a new run starts from zero
        c.latest = tick(0, corral: true)
        #expect(!c.isBehind(tick(0, corral: true)))            // corral ticks all read zero and all count
        #expect(!c.isBehind(tick(0)) && !c.isAhead(tick(5)))   // corral to race
        c.latest = tick(600)
        #expect(!c.isBehind(tick(590, state: .paused)))
        c.latest = nil
        #expect(!c.isAhead(tick(5)) && !c.isBehind(tick(5)))
    }
}
