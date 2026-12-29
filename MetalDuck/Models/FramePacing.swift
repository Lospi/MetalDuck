//
//  FramePacing.swift
//  MetalDuck
//

import CoreMedia

/// Spreads the frames produced for one input interval evenly over that interval.
nonisolated enum FramePacing {
    /// Maximum inter-frame duration (seconds) used for interpolation pacing.
    /// Longer gaps (e.g., static screen pauses) fall back to the nominal capture interval.
    static let maxFrameDuration: Double = 0.25

    /// Computes evenly-spaced presentation offsets (in seconds from now) for one input interval.
    static func presentationOffsets(
        previousPTS: CMTime?,
        currentPTS: CMTime,
        fallbackFPS: Int,
        totalFrames: Int
    ) -> [Double] {
        guard totalFrames > 0 else { return [] }

        var duration = min(1.0 / Double(max(1, fallbackFPS)), maxFrameDuration)
        if let previousPTS {
            // Invalid timestamps convert to NaN, which the finite check rejects.
            let rawDelta = CMTimeGetSeconds(currentPTS) - CMTimeGetSeconds(previousPTS)
            if rawDelta.isFinite, rawDelta > 0, rawDelta <= maxFrameDuration {
                duration = rawDelta
            }
        }

        let step = duration / Double(totalFrames)
        return (0..<totalFrames).map { step * Double($0) }
    }
}
