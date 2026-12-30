//
//  CaptureFrameHandoffTests.swift
//  MetalDuckTests
//

import Foundation
import ScreenCaptureKit
import Testing
@testable import MetalDuck

struct CaptureFrameHandoffTests {
    private enum DummyError: Error {
        case unexpected
    }

    @Test("Two waiting frames fit without a drop", .tags(.capture))
    func jitterWithinCapacityIsNotDropped() async throws {
        let (stream, handoff) = CaptureFrameHandoff<Int>.make()
        handoff.yield(1)
        handoff.yield(2)
        handoff.continuation.finish()

        #expect(try await collect(stream) == [1, 2])
        #expect(handoff.dropCount == 0)
    }

    @Test("A backlog keeps the newest two frames in order and counts the rest", .tags(.capture))
    func backlogKeepsNewestFrames() async throws {
        let (stream, handoff) = CaptureFrameHandoff<Int>.make()
        for frame in 1...5 { handoff.yield(frame) }
        #expect(handoff.dropCount == 3)
        handoff.continuation.finish()

        #expect(try await collect(stream) == [4, 5])
        #expect(handoff.dropCount == 3)
    }

    @Test("Consuming a frame frees its slot", .tags(.capture))
    func consumingFreesCapacity() async throws {
        let (stream, handoff) = CaptureFrameHandoff<Int>.make()
        var iterator = stream.makeAsyncIterator()
        handoff.yield(1)
        handoff.yield(2)
        #expect(try await iterator.next() == 1)
        handoff.yield(3)
        #expect(handoff.dropCount == 0)
        handoff.yield(4)
        #expect(handoff.dropCount == 1)
        #expect(try await iterator.next() == 3)
        #expect(try await iterator.next() == 4)
    }

    @Test("Each session counts its own drops from zero", .tags(.capture))
    func sessionsCountIndependently() {
        let (firstStream, first) = CaptureFrameHandoff<Int>.make()
        let (secondStream, second) = CaptureFrameHandoff<Int>.make()
        withExtendedLifetime((firstStream, secondStream)) {
            for frame in 1...4 { first.yield(frame) }
            #expect(first.dropCount == 2)
            #expect(second.dropCount == 0)

            for frame in 1...3 { second.yield(frame) }
            #expect(first.dropCount == 2)
            #expect(second.dropCount == 1)
        }
    }

    @Test("Frames offered after the stream finishes are not drops", .tags(.capture))
    func framesAfterFinishAreNotCounted() async throws {
        let (stream, handoff) = CaptureFrameHandoff<Int>.make()
        for frame in 1...3 { handoff.yield(frame) }
        handoff.continuation.finish()
        for frame in 4...6 { handoff.yield(frame) }

        #expect(handoff.dropCount == 1)
        #expect(try await collect(stream) == [2, 3])
    }

    @Test("An error still reaches the consumer after the waiting frames", .tags(.capture))
    func errorFollowsWaitingFrames() async throws {
        let (stream, handoff) = CaptureFrameHandoff<Int>.make()
        for frame in 1...3 { handoff.yield(frame) }
        handoff.continuation.finish(throwing: DummyError.unexpected)

        var iterator = stream.makeAsyncIterator()
        #expect(try await iterator.next() == 2)
        #expect(try await iterator.next() == 3)
        await #expect(throws: DummyError.self) { try await collect(stream) }
    }

    @Test("Frames offered after the consumer is cancelled are not drops", .tags(.capture))
    func framesAfterCancellationAreNotCounted() async throws {
        let (stream, handoff) = CaptureFrameHandoff<Int>.make()
        let consumer = Task { try await collect(stream) }
        consumer.cancel()
        _ = try await consumer.value
        for frame in 1...5 { handoff.yield(frame) }

        #expect(handoff.dropCount == 0)
    }

    @Test("Concurrent producers lose no drop counts", .tags(.capture))
    func concurrentDropsAreAllCounted() {
        let (stream, handoff) = CaptureFrameHandoff<Int>.make()
        withExtendedLifetime(stream) {
            DispatchQueue.concurrentPerform(iterations: 1_000) { handoff.yield($0) }
            #expect(handoff.dropCount == 998)
        }
    }

    @MainActor
    @Test("Managers without an active session or drop tracking report zero", .tags(.capture))
    func managersDefaultToZero() {
        let untracked: any CaptureManaging = UntrackedCaptureManager()
        let idle: any CaptureManaging = ScreenCaptureManager(settings: CaptureSettings())
        #expect(untracked.captureDropCount == 0)
        #expect(idle.captureDropCount == 0)
    }
}

private func collect(_ stream: AsyncThrowingStream<Int, Error>) async throws -> [Int] {
    var frames: [Int] = []
    for try await frame in stream { frames.append(frame) }
    return frames
}

/// Relies on the protocol's default `captureDropCount`.
@MainActor
private final class UntrackedCaptureManager: CaptureManaging {
    func startCapture(
        filter: SCContentFilter?,
        onActivityChange: @escaping @Sendable (Bool) -> Void
    ) async throws -> AsyncThrowingStream<CapturedFrame, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func stopCapture() async {}
    func updateFrameRate(_ frameRate: Int) async throws {}
    func updateContentFilter(_ filter: SCContentFilter) async {}
}
