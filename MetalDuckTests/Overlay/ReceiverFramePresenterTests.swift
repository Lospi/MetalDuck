import AVFoundation
import CoreMedia
import Testing
@testable import MetalDuck

@MainActor
struct ReceiverFramePresenterTests {
    private nonisolated func makeSample() throws -> sending CMSampleBuffer {
        var pixelBuffer: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, nil, &pixelBuffer)
        let image = try #require(pixelBuffer)
        return try CMSampleBuffer(
            imageBuffer: image,
            formatDescription: CMVideoFormatDescription(imageBuffer: image),
            sampleTiming: CMSampleTimingInfo(
                duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid
            )
        )
    }

    /// Never suspends, so the queue's worker cannot start and nothing reaches the renderer.
    @Test("The presenter reports its queue's evictions, not flushed frames")
    @available(macOS 27.0, *)
    func evictionCount() throws {
        let layer = AVSampleBufferDisplayLayer()
        let presenter = ReceiverFramePresenter(renderer: layer.sampleBufferRenderer) { _ in }
        defer { presenter.stop() }

        for _ in 0..<4 { presenter.enqueue(try makeSample()) }
        #expect(presenter.evictionCount == 0)
        for _ in 0..<2 { presenter.enqueue(try makeSample()) }
        #expect(presenter.evictionCount == 2)

        presenter.flush()
        #expect(presenter.evictionCount == 2)
        presenter.stop()
        presenter.enqueue(try makeSample())
        #expect(presenter.evictionCount == 2)
    }
}
