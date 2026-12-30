import CoreMedia
import Testing
@testable import MetalDuck

struct FramePacingTests {
    private func pts(_ seconds: Double) -> CMTime {
        CMTime(seconds: seconds, preferredTimescale: 1_000_000)
    }

    @Test("A batch has one anchor, 10 ms of lead and evenly spaced frames",
          .tags(.timing), arguments: [30, 60, 120], [2, 3, 4])
    func batch(fps: Int, count: Int) {
        var pacing = FramePacing()
        let batch = pacing.schedule(now: 10, sourcePTS: .zero, fps: fps, count: count)
        #expect(!batch.requiresFlush)
        #expect(batch.timestamps.count == count)
        for (index, time) in batch.timestamps.enumerated() {
            let expected = 10.010 + Double(index) / Double(fps * count)
            #expect(abs(time.seconds - expected) < 0.000001)
        }
    }

    @Test("An early completion never overlaps a previous batch", .tags(.timing))
    func earlyCompletion() throws {
        var pacing = FramePacing()
        let first = pacing.schedule(now: 1, sourcePTS: .zero, fps: 30, count: 4)
        let second = pacing.schedule(now: 1.019, sourcePTS: pts(1 / 30), fps: 30, count: 4)
        let last = try #require(first.timestamps.last)
        let next = try #require(second.timestamps.first)
        #expect(abs(next.seconds - last.seconds - 1 / 120) < 0.000002)
        #expect(second.timestamps.count == 4)
    }

    @Test("A late batch gets a fresh deadline and never plays catch-up", .tags(.timing))
    func lateCompletion() {
        var pacing = FramePacing()
        _ = pacing.schedule(now: 1, sourcePTS: .zero, fps: 30, count: 3)
        let late = pacing.schedule(now: 1.1, sourcePTS: pts(1 / 30), fps: 30, count: 3)
        #expect(late.timestamps.first == pts(1.110))
    }

    @Test("Catch-up bursts bound lead and shed outputs without rewinding", .tags(.timing))
    func burst() {
        var pacing = FramePacing()
        var times: [CMTime] = []
        for i in 0..<20 {
            let now = Double(i) / 1000
            let batch = pacing.schedule(now: now, sourcePTS: pts(Double(i) / 30), fps: 30, count: 4)
            #expect(!batch.requiresFlush)
            for time in batch.timestamps {
                #expect(time.seconds <= now + 0.010 + 1 / 30 + 3 / 120 + 0.000001)
            }
            times += batch.timestamps
        }
        #expect(times.count >= 8)
        #expect(times.count < 20 * 4)
        #expect(zip(times, times.dropFirst()).allSatisfy { $0 < $1 })
        let recovered = pacing.schedule(now: 0.2, sourcePTS: pts(20 / 30), fps: 30, count: 4)
        #expect(recovered.timestamps.first == pts(0.210))
        #expect(recovered.timestamps.count == 4)
    }

    @Test("Discontinuous input flushes the old timeline", .tags(.timing), arguments: [
        CMTime.zero, CMTime(value: -1, timescale: 30), CMTime(value: 1, timescale: 1),
        CMTime.invalid, CMTime.indefinite, CMTime.positiveInfinity
    ])
    func discontinuity(source: CMTime) {
        var pacing = FramePacing()
        _ = pacing.schedule(now: 0, sourcePTS: .zero, fps: 30, count: 4)
        let next = pacing.schedule(now: 0.01, sourcePTS: source, fps: 30, count: 4)
        #expect(next.requiresFlush)
        #expect(next.timestamps.first == pts(0.020))
        #expect(next.timestamps.last == pts(0.045))
    }

    @Test("Rate and multiplier changes each start a fresh timeline", .tags(.timing))
    func reconfiguration() {
        var pacing = FramePacing()
        _ = pacing.schedule(now: 0, sourcePTS: .zero, fps: 30, count: 4)
        let rate = pacing.schedule(now: 0.01, sourcePTS: pts(0.01), fps: 60, count: 4)
        #expect(rate.requiresFlush)
        #expect(rate.timestamps.first == pts(0.020))
        let multiplier = pacing.schedule(now: 0.02, sourcePTS: pts(0.02), fps: 60, count: 2)
        #expect(multiplier.requiresFlush)
        #expect(multiplier.timestamps.first == pts(0.030))
    }

    @Test("Sustained slower input widens spacing while a single lost input does not", .tags(.timing))
    func measuredCadence() throws {
        var pacing = FramePacing()
        for i in 0...6 {
            let t = Double(i) / 30
            let batch = pacing.schedule(now: t, sourcePTS: pts(t), fps: 60, count: 2)
            let first = try #require(batch.timestamps.first)
            let last = try #require(batch.timestamps.last)
            let expected: Double = i < 5 ? 1 / 120 : 1 / 60
            #expect(abs(last.seconds - first.seconds - expected) < 0.000002)
        }
    }

    @Test("A missed capture does not stretch a steady timeline", .tags(.timing))
    func isolatedGap() throws {
        var pacing = FramePacing()
        for i in 0..<5 {
            let t = Double(i) / 30
            _ = pacing.schedule(now: t, sourcePTS: pts(t), fps: 30, count: 4)
        }
        let batch = pacing.schedule(now: 0.2, sourcePTS: pts(0.2), fps: 30, count: 4)
        let last = try #require(batch.timestamps.last)
        #expect(last == pts(0.235))
    }

    @Test("An invalid previous timestamp cannot poison the next batch", .tags(.timing))
    func invalidPrevious() {
        var pacing = FramePacing()
        _ = pacing.schedule(now: 0, sourcePTS: .invalid, fps: 60, count: 2)
        let batch = pacing.schedule(now: 0.005, sourcePTS: .zero, fps: 60, count: 2)
        #expect(batch.requiresFlush)
        #expect(batch.timestamps.first == pts(0.015))
    }

    @Test("Invalid clock and empty batches do not advance the schedule", .tags(.timing))
    func invalidInputs() {
        var pacing = FramePacing()
        #expect(pacing.schedule(now: .nan, sourcePTS: .zero, fps: 30, count: 4).timestamps.isEmpty)
        #expect(pacing.schedule(now: 5, sourcePTS: .zero, fps: 30, count: 0).timestamps.isEmpty)
        let batch = pacing.schedule(now: 0, sourcePTS: .zero, fps: 30, count: 2)
        #expect(!batch.requiresFlush)
        #expect(batch.timestamps.first == pts(0.010))
    }
}
