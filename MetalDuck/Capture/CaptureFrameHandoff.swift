//
//  CaptureFrameHandoff.swift
//  MetalDuck
//

import Foundation
import os

/// Bounded handoff from the ScreenCaptureKit queue to the capture loop, for one capture session.
///
/// Only the newest `capacity` waiting frames are kept: enough to absorb small jitter, while a
/// consumer that stays too slow loses the oldest frames instead of building up latency.
nonisolated final class CaptureFrameHandoff<Frame: Sendable>: Sendable {
    typealias Stream = AsyncThrowingStream<Frame, Error>

    let continuation: Stream.Continuation
    private let drops = OSAllocatedUnfairLock(initialState: 0)

    private init(continuation: Stream.Continuation) {
        self.continuation = continuation
    }

    /// The stream is returned rather than stored, so that releasing it still ends the handoff.
    static func make(capacity: Int = 2) -> (stream: Stream, handoff: CaptureFrameHandoff) {
        let (stream, continuation) = Stream.makeStream(bufferingPolicy: .bufferingNewest(capacity))
        return (stream, CaptureFrameHandoff(continuation: continuation))
    }

    /// Frames discarded because the consumer was behind. Frames offered after the stream ended
    /// are not counted.
    var dropCount: Int {
        drops.withLock { $0 }
    }

    func yield(_ frame: Frame) {
        if case .dropped = continuation.yield(frame) {
            drops.withLock { $0 += 1 }
        }
    }
}
