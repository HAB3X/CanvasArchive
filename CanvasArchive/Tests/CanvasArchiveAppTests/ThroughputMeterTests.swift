import Testing
import Foundation
@testable import CanvasArchiveApp

@Suite("Live speed and time left")
struct ThroughputMeterTests {

    @Test("Speed and time left come from the last few seconds")
    func recentPace() {
        var m = ThroughputMeter()
        let t0 = Date(timeIntervalSince1970: 0)
        m.record(bytes: 0, fraction: 0, at: t0)
        #expect(m.label == nil)                      // one sample: nothing to say
        m.record(bytes: 10_000_000, fraction: 0.1, at: t0.addingTimeInterval(10))
        #expect(m.bytesPerSecond == 1_000_000)
        #expect(m.secondsLeft.map { ($0 * 10).rounded() / 10 } == 90)
        #expect(m.label == "1 MB/s · about 2 min left")
        // Older than the window: forgotten, so a stall shows as no time left.
        m.record(bytes: 10_000_000, fraction: 0.1, at: t0.addingTimeInterval(40))
        m.record(bytes: 10_000_000, fraction: 0.1, at: t0.addingTimeInterval(45))
        #expect(m.secondsLeft == nil)
        #expect(m.label == nil)
    }

    @Test("Time left reads naturally")
    func wording() {
        #expect(ThroughputMeter.timeLeft(20) == "less than a minute left")
        #expect(ThroughputMeter.timeLeft(600) == "about 10 min left")
        #expect(ThroughputMeter.timeLeft(5400) == "about 1.5 h left")
    }
}

@Suite("Pause and resume")
struct PauseResumeTests {
    @Test("Paused courses keep their order and appear once")
    func merge() {
        #expect(SyncCoordinator.merge([3, 1], [1, 7], into: [5]) == [5, 3, 1, 7])
        #expect(SyncCoordinator.merge([], into: []) == [])
    }
}
