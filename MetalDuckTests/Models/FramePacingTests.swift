import CoreMedia
import Testing
@testable import MetalDuck

@MainActor
struct FramePacingTests {
    private nonisolated static let start = CMTime(value: 6000, timescale: 600)

    private func expectEven(_ offsets: [Double], count: Int, over duration: Double) {
        #expect(offsets.count == count)
        for (index, offset) in offsets.enumerated() {
            #expect(abs(offset - duration * Double(index) / Double(count)) < 1e-9)
        }
    }

    @Test("Frames are spread evenly over the measured gap", .tags(.timing), arguments: [30, 60], [2, 3, 4])
    func spreadsOverMeasuredGap(fps: Int, totalFrames: Int) {
        let offsets = FramePacing.presentationOffsets(
            previousPTS: Self.start,
            currentPTS: CMTimeAdd(Self.start, CMTime(value: 1, timescale: CMTimeScale(fps))),
            fallbackFPS: 24, // differs from the gap, so using the fallback would fail
            totalFrames: totalFrames
        )
        expectEven(offsets, count: totalFrames, over: 1.0 / Double(fps))
    }

    @Test("The first frame uses the nominal capture interval", .tags(.timing))
    func firstFrameUsesFallback() {
        let offsets = FramePacing.presentationOffsets(
            previousPTS: nil, currentPTS: Self.start, fallbackFPS: 60, totalFrames: 2
        )
        expectEven(offsets, count: 2, over: 1.0 / 60.0)
    }

    @Test("Unusable gaps use the nominal capture interval", .tags(.timing), arguments: [
        start, // zero delta
        CMTimeSubtract(start, CMTime(value: 1, timescale: 60)), // negative delta
        CMTimeAdd(start, CMTime(value: 10, timescale: 1)), // static screen
        CMTime.invalid,
        CMTime.indefinite,
        CMTime.positiveInfinity,
    ])
    func unusableGapUsesFallback(currentPTS: CMTime) {
        let offsets = FramePacing.presentationOffsets(
            previousPTS: Self.start, currentPTS: currentPTS, fallbackFPS: 30, totalFrames: 4
        )
        expectEven(offsets, count: 4, over: 1.0 / 30.0)
    }

    @Test("An invalid previous timestamp uses the nominal capture interval", .tags(.timing))
    func invalidPreviousTimestampUsesFallback() {
        let offsets = FramePacing.presentationOffsets(
            previousPTS: .invalid, currentPTS: Self.start, fallbackFPS: 30, totalFrames: 2
        )
        expectEven(offsets, count: 2, over: 1.0 / 30.0)
    }

    @Test("The fallback interval never exceeds the maximum", .tags(.timing), arguments: [-1, 0, 1])
    func fallbackIsCapped(fallbackFPS: Int) {
        let offsets = FramePacing.presentationOffsets(
            previousPTS: nil, currentPTS: Self.start, fallbackFPS: fallbackFPS, totalFrames: 2
        )
        expectEven(offsets, count: 2, over: FramePacing.maxFrameDuration)
    }

    @Test("No frames means no offsets", .tags(.timing), arguments: [0, -1])
    func noFrames(totalFrames: Int) {
        #expect(FramePacing.presentationOffsets(
            previousPTS: nil, currentPTS: Self.start, fallbackFPS: 60, totalFrames: totalFrames
        ).isEmpty)
    }
}
