import Foundation

/// Decides whether frame interpolation is too slow for the capture rate.
///
/// The OS-advertised limits only say a resolution can run, not that it runs in real time.
/// Frames are processed one at a time, so when one frame takes longer than the interval between
/// captured frames, the rest are dropped and the output ends up slower than plain passthrough.
///
/// A full window asks for a step-down when either is true:
/// - the median processing time exceeds the capture interval;
/// - the median uses at least `nearBudgetRatio` of the interval and at least
///   `backlogFrameRatio` of the frames were already `backlogAgeInIntervals` old when processing
///   started. Work outside the measured time can then use up the remaining headroom.
///
/// Old input alone is not enough: with fast processing the delay comes from elsewhere, and a
/// lower resolution would not remove it.
struct InterpolationThroughputMonitor {
    /// Frames ignored after the model becomes ready, while timings settle.
    static let warmUpFrameCount = 10
    /// Frames judged together, so one slow frame does not trigger a step-down.
    static let windowSize = 30
    /// Share of the capture interval above which processing has too little headroom to drain a backlog.
    static let nearBudgetRatio = 0.85
    /// Input age, in capture intervals, that counts as backlogged: a newer frame is already due.
    /// Keep this at 1. The capture handoff holds the newest two frames, so under steady overload
    /// the frame taken from it is only one to two intervals old, plus delivery latency.
    static let backlogAgeInIntervals = 1.0
    /// Share of a window's frames that must be backlogged, so jitter and short bursts are ignored.
    static let backlogFrameRatio = 0.8

    private(set) var isOverloaded = false
    private var skippedFrames = 0
    private var backloggedFrames = 0
    private var samples: [Double] = []

    /// Records how long one input frame took to process.
    ///
    /// All values are in seconds. `inputAge` is how long after its capture timestamp the frame
    /// started processing; it must not include `processingTime`. A negative or non-finite age is
    /// treated as unknown: the timing still counts, but not as evidence of a backlog.
    ///
    /// Returns the window's median processing time when a full window shows the processor cannot
    /// keep up with `frameInterval`, and nil otherwise. After a backlog verdict the median can be
    /// below `frameInterval`. Each window is judged once and discarded.
    mutating func observe(processingTime: Double, frameInterval: Double, inputAge: Double = 0) -> Double? {
        guard processingTime > 0, processingTime.isFinite,
              frameInterval > 0, frameInterval.isFinite else { return nil }

        guard skippedFrames >= Self.warmUpFrameCount else {
            skippedFrames += 1
            return nil
        }

        samples.append(processingTime)
        if inputAge.isFinite, inputAge >= frameInterval * Self.backlogAgeInIntervals {
            backloggedFrames += 1
        }
        guard samples.count >= Self.windowSize else { return nil }

        let median = samples.sorted()[samples.count / 2]
        let isBacklogged = Double(backloggedFrames) >= Double(samples.count) * Self.backlogFrameRatio
        clearWindow()

        let isOverBudget = median > frameInterval
        let isNearBudget = median >= frameInterval * Self.nearBudgetRatio
        isOverloaded = isOverBudget || (isNearBudget && isBacklogged)
        return isOverloaded ? median : nil
    }

    mutating func reset() {
        isOverloaded = false
        skippedFrames = 0
        clearWindow()
    }

    private mutating func clearWindow() {
        samples.removeAll(keepingCapacity: true)
        backloggedFrames = 0
    }
}
