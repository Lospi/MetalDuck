import AppKit
import CoreMedia
import CoreVideo
import Testing
@testable import MetalDuck

@MainActor
struct OverlayPacingTests {
    /// Stay on the main actor without suspending. The presentation worker cannot
    /// consume a pending buffer between submissions, making evictions deterministic.
    @Test("The HUD separates capture and queue losses and resets on a new display", .tags(.timing))
    @available(macOS 27.0, *)
    func dropCounters() throws {
        let overlay = OverlayManager()
        let size = CGSize(width: 640, height: 360)
        overlay.createDisplayWindow(contentSize: size)
        defer { overlay.close() }

        var image: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, nil, &image)
        let buffers = Array(repeating: try #require(image), count: 4)
        #expect(overlay.enqueueBatch(buffers, sourcePTS: .zero, fps: 30) == 4)
        let second = CMTime(value: 1, timescale: 30)
        #expect(overlay.enqueueBatch(buffers, sourcePTS: second, fps: 30) == 4)
        #expect(overlay.presentationDropCount == 4)
        #expect(overlay.processingDropCount == 0)

        overlay.updateDebugInfo(fps: 120, sourceFPS: 30, captureDrops: 7, effectiveCaptureFPS: 30,
                                autoCaptureFPS: false, estimatedGameFPS: nil, status: "Interpolating",
                                captureRes: size, processingRes: size, mode: "Frame Interpolation")
        let view = try #require(overlay.testingDisplayWindow?.contentView)
        let hud = try #require(view.subviews.compactMap { $0 as? NSTextField }.first)
        #expect(hud.stringValue.contains("Capture 7 · Processing 0 · Queue 4"))
        #expect(hud.stringValue.contains("Submitted: 120 FPS"))

        overlay.setContentActive(false)
        #expect(overlay.enqueueBatch(buffers, sourcePTS: second, fps: 30) == 0)
        #expect(overlay.presentationDropCount == 4)
        overlay.createDisplayWindow(contentSize: size)
        #expect(overlay.presentationDropCount == 0)
        #expect(overlay.processingDropCount == 0)
    }
}
