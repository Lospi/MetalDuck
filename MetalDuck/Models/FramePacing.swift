import CoreMedia

/// One timeline per renderer. Source timestamps describe cadence, while the
/// renderer clock determines the earliest time a batch can be presented.
nonisolated struct FramePacing {
    static let minimumLead = 0.010
    static let maxFrameDuration = 0.25

    struct Batch {
        /// Keep the newest outputs when there are fewer slots than buffers.
        let timestamps: [CMTime]
        let requiresFlush: Bool
    }

    private var previousPTS: CMTime?
    private var previousFPS = 0
    private var previousCount = 0
    private var nextTime: Double?
    private var intervals: [Double] = []

    static func isContinuous(from previous: CMTime, to current: CMTime) -> Bool {
        let gap = current.seconds - previous.seconds
        return gap.isFinite && gap > 0 && gap <= maxFrameDuration
    }

    mutating func schedule(now: Double, sourcePTS: CMTime, fps: Int, count: Int) -> Batch {
        guard count > 0, now.isFinite else {
            return Batch(timestamps: [], requiresFlush: false)
        }

        let nominal = min(1 / Double(max(1, fps)), Self.maxFrameDuration)
        let discontinuity = previousPTS.map { !Self.isContinuous(from: $0, to: sourcePTS) } ?? false
        let reset = previousPTS != nil && (discontinuity || fps != previousFPS || count != previousCount)
        if reset {
            self = FramePacing()
        } else if let previousPTS {
            if intervals.count == 5 { intervals.removeFirst() }
            intervals.append(sourcePTS.seconds - previousPTS.seconds)
        }
        previousPTS = sourcePTS
        previousFPS = fps
        previousCount = count

        // Ignore isolated missed captures. A consistently slower game (e.g. 30 fps
        // captured at 60) needs wider spacing, capped at a 15 fps input interval.
        var duration = nominal
        if intervals.count == 5 {
            let median = intervals.sorted()[2]
            if median > nominal * 1.25 {
                duration = min(median, 1 / 15)
            }
        }

        let step = duration / Double(count)
        let earliest = now + Self.minimumLead
        let anchor = max(earliest, nextTime ?? earliest)
        // A burst of completed work must not keep extending the timeline. Allow
        // one extra input interval (at most 33 ms), then skip oldest outputs
        // instead of rewinding into already submitted timestamps.
        let latest = earliest + min(duration, 1 / 30) + Double(count - 1) * step
        var times: [CMTime] = []
        for i in 0..<count {
            let time = anchor + Double(i) * step
            guard time <= latest + 1e-9 else { break }
            times.append(CMTime(seconds: time, preferredTimescale: 1_000_000))
        }
        if !times.isEmpty {
            nextTime = anchor + Double(times.count) * step
        }
        return Batch(timestamps: times, requiresFlush: reset)
    }
}
