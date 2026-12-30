import Testing
@testable import MetalDuck

@MainActor
struct InterpolationThroughputMonitorTests {
    private static let sixtyFPS = 1.0 / 60.0
    private static let framesUntilVerdict =
        InterpolationThroughputMonitor.warmUpFrameCount + InterpolationThroughputMonitor.windowSize

    /// Feeds the same timing until a verdict is due and returns every verdict produced.
    private func verdicts(
        _ monitor: inout InterpolationThroughputMonitor,
        processingTime: Double,
        frames: Int,
        frameInterval: Double = sixtyFPS,
        inputAge: Double = 0
    ) -> [Double] {
        (0..<frames).compactMap { _ in
            monitor.observe(processingTime: processingTime, frameInterval: frameInterval, inputAge: inputAge)
        }
    }

    @Test("Processing slower than the capture interval asks for a step-down", .tags(.upscaling, .timing))
    func slowProcessingStepsDown() {
        var monitor = InterpolationThroughputMonitor()
        let result = verdicts(&monitor, processingTime: 0.094, frames: Self.framesUntilVerdict)
        #expect(result == [0.094])
    }

    @Test("Processing that keeps up never asks for a step-down", .tags(.upscaling, .timing))
    func fastProcessingStays() {
        var monitor = InterpolationThroughputMonitor()
        let result = verdicts(&monitor, processingTime: 0.011, frames: Self.framesUntilVerdict * 3)
        #expect(result.isEmpty)
    }

    @Test("No verdict is given before warm-up and a full window have passed", .tags(.upscaling, .timing))
    func waitsForAFullWindow() {
        var monitor = InterpolationThroughputMonitor()
        let result = verdicts(&monitor, processingTime: 0.094, frames: Self.framesUntilVerdict - 1)
        #expect(result.isEmpty)
    }

    @Test("A few slow frames in an otherwise fast window are ignored", .tags(.upscaling, .timing))
    func outliersAreIgnored() {
        var monitor = InterpolationThroughputMonitor()
        var result: [Double] = []
        for frame in 0..<Self.framesUntilVerdict {
            let time = frame % 5 == 0 ? 0.2 : 0.011
            if let verdict = monitor.observe(processingTime: time, frameInterval: Self.sixtyFPS) {
                result.append(verdict)
            }
        }
        #expect(result.isEmpty)
    }

    @Test("The same timing can be acceptable at a lower capture rate", .tags(.upscaling, .timing))
    func verdictDependsOnCaptureRate() {
        var monitor = InterpolationThroughputMonitor()
        let result = verdicts(&monitor, processingTime: 0.025, frames: Self.framesUntilVerdict, frameInterval: 1.0 / 30.0)
        #expect(result.isEmpty)
    }

    @Test("Reset starts warm-up again", .tags(.upscaling, .timing))
    func resetRestartsWarmUp() {
        var monitor = InterpolationThroughputMonitor()
        _ = verdicts(&monitor, processingTime: 0.094, frames: Self.framesUntilVerdict - 1)
        monitor.reset()
        #expect(monitor.observe(processingTime: 0.094, frameInterval: Self.sixtyFPS) == nil)
    }

    @Test("Invalid timings are ignored", .tags(.upscaling, .timing))
    func invalidInputIsIgnored() {
        var monitor = InterpolationThroughputMonitor()
        #expect(monitor.observe(processingTime: 0, frameInterval: Self.sixtyFPS) == nil)
        #expect(monitor.observe(processingTime: 0.094, frameInterval: 0) == nil)
    }

    @Test("Non-finite timings do not advance warm-up or the window", .tags(.upscaling, .timing))
    func nonFiniteTimingsAreIgnored() {
        var monitor = InterpolationThroughputMonitor()
        for invalid in [Double.nan, .infinity] {
            _ = verdicts(&monitor, processingTime: invalid, frames: Self.framesUntilVerdict)
            _ = verdicts(&monitor, processingTime: 0.094, frames: Self.framesUntilVerdict, frameInterval: invalid)
        }
        #expect(verdicts(&monitor, processingTime: 0.094, frames: Self.framesUntilVerdict - 1).isEmpty)
        #expect(verdicts(&monitor, processingTime: 0.094, frames: 1) == [0.094])
    }

    // MARK: - Backlog

    private static let nearBudget = sixtyFPS * 0.9
    private static let backlogAge = sixtyFPS * 1.5

    @Test("A sustained backlog steps down when processing narrowly fits the interval", .tags(.upscaling, .timing))
    func backlogNearBudgetStepsDown() {
        var monitor = InterpolationThroughputMonitor()
        let result = verdicts(
            &monitor, processingTime: Self.nearBudget, frames: Self.framesUntilVerdict, inputAge: Self.backlogAge
        )
        #expect(result == [Self.nearBudget])
    }

    @Test("Near-budget processing stays without a backlog", .tags(.upscaling, .timing), arguments: [0, 0.9])
    func nearBudgetWithoutBacklogStays(ageInIntervals: Double) {
        var monitor = InterpolationThroughputMonitor()
        let result = verdicts(
            &monitor, processingTime: Self.nearBudget, frames: Self.framesUntilVerdict * 3,
            inputAge: Self.sixtyFPS * ageInIntervals
        )
        #expect(result.isEmpty)
    }

    @Test("Old input does not step down when processing has headroom", .tags(.upscaling, .timing))
    func backlogWithHeadroomStays() {
        var monitor = InterpolationThroughputMonitor()
        let result = verdicts(
            &monitor, processingTime: Self.sixtyFPS * 0.8, frames: Self.framesUntilVerdict * 3,
            inputAge: Self.backlogAge
        )
        #expect(result.isEmpty)
    }

    @Test("Only a backlog across most of the window counts", .tags(.upscaling, .timing), arguments: [
        (backlogged: 23, stepsDown: false), (backlogged: 24, stepsDown: true),
    ])
    func backlogMustBeSustained(backlogged: Int, stepsDown: Bool) {
        var monitor = InterpolationThroughputMonitor()
        _ = verdicts(
            &monitor, processingTime: Self.nearBudget, frames: InterpolationThroughputMonitor.warmUpFrameCount
        )
        var result = verdicts(
            &monitor, processingTime: Self.nearBudget, frames: backlogged, inputAge: Self.backlogAge
        )
        result += verdicts(
            &monitor, processingTime: Self.nearBudget,
            frames: InterpolationThroughputMonitor.windowSize - backlogged
        )
        #expect(result.isEmpty == !stepsDown)
    }

    @Test("An invalid input age is not a backlog but keeps the timing", .tags(.upscaling, .timing),
          arguments: [-1, Double.nan, .infinity, -.infinity])
    func invalidInputAge(age: Double) {
        var monitor = InterpolationThroughputMonitor()
        #expect(verdicts(
            &monitor, processingTime: Self.nearBudget, frames: Self.framesUntilVerdict, inputAge: age
        ).isEmpty)
        monitor.reset()
        #expect(verdicts(
            &monitor, processingTime: 0.094, frames: Self.framesUntilVerdict, inputAge: age
        ) == [0.094])
    }

    @Test("Backlog seen during warm-up or before a reset is forgotten", .tags(.upscaling, .timing))
    func backlogIsClearedByWarmUpAndReset() {
        var monitor = InterpolationThroughputMonitor()
        _ = verdicts(
            &monitor, processingTime: Self.nearBudget, frames: Self.framesUntilVerdict - 1, inputAge: Self.backlogAge
        )
        monitor.reset()
        _ = verdicts(
            &monitor, processingTime: Self.nearBudget, frames: InterpolationThroughputMonitor.warmUpFrameCount,
            inputAge: Self.backlogAge
        )
        let result = verdicts(
            &monitor, processingTime: Self.nearBudget, frames: InterpolationThroughputMonitor.windowSize
        )
        #expect(result.isEmpty)
    }

    @Test("Backlogged frames do not carry over to the next window", .tags(.upscaling, .timing))
    func backlogDoesNotCarryOver() {
        var monitor = InterpolationThroughputMonitor()
        _ = verdicts(
            &monitor, processingTime: Self.nearBudget, frames: InterpolationThroughputMonitor.warmUpFrameCount
        )
        var result: [Double] = []
        for _ in 0..<2 {
            result += verdicts(&monitor, processingTime: Self.nearBudget, frames: 15, inputAge: Self.backlogAge)
            result += verdicts(&monitor, processingTime: Self.nearBudget, frames: 15)
        }
        #expect(result.isEmpty)
    }

    @Test("The overload warning clears on recovery and reset", .tags(.upscaling, .timing))
    func warningTracksVerdict() {
        var monitor = InterpolationThroughputMonitor()
        _ = verdicts(&monitor, processingTime: 0.05, frames: Self.framesUntilVerdict)
        #expect(monitor.isOverloaded)
        _ = verdicts(&monitor, processingTime: 0.005, frames: InterpolationThroughputMonitor.windowSize)
        #expect(!monitor.isOverloaded)
        _ = verdicts(&monitor, processingTime: 0.05, frames: InterpolationThroughputMonitor.windowSize)
        #expect(monitor.isOverloaded)
        monitor.reset()
        #expect(!monitor.isOverloaded)
    }
}
