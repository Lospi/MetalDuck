import AppKit
import AVFoundation
import Testing
@testable import MetalDuck

@MainActor
@Suite(.serialized)
struct OverlayWindowLifecycleTests {
    private static let size = CGSize(width: 640, height: 360)

    @Test("Closing the standalone window reports it once and leaves cleanup safe", .tags(.capture))
    func userCloseReportsOnce() throws {
        let overlay = OverlayManager()
        var closedCount = 0
        overlay.onDisplayWindowClosed = { closedCount += 1 }

        // The pool drains any release AppKit deferred, so an over-release crashes here.
        try autoreleasepool {
            overlay.createDisplayWindow(contentSize: Self.size)
            overlay.show()
            let window = try #require(overlay.testingDisplayWindow)
            #expect(!window.isReleasedWhenClosed)
            window.close()
        }
        #expect(closedCount == 1)

        // A late activity change must not bring the closed window back.
        overlay.setContentActive(true)
        #expect(!overlay.isDisplayWindowVisible)

        overlay.close()
        #expect(closedCount == 1)
        #expect(!overlay.hasDisplayWindow)
    }

    @Test("The close callback may close the overlay itself", .tags(.capture))
    func closingInsideCallback() throws {
        let overlay = OverlayManager()
        var closedCount = 0
        overlay.onDisplayWindowClosed = {
            closedCount += 1
            overlay.close()
        }
        overlay.createDisplayWindow(contentSize: Self.size)
        try #require(overlay.testingDisplayWindow).close()
        #expect(closedCount == 1)
        overlay.onDisplayWindowClosed = nil
    }

    @Test("Programmatic close does not report a user close", .tags(.capture))
    func programmaticCloseIsSilent() throws {
        let overlay = OverlayManager()
        var closedCount = 0
        overlay.onDisplayWindowClosed = { closedCount += 1 }
        overlay.createDisplayWindow(contentSize: Self.size)
        overlay.show()
        let window = try #require(overlay.testingDisplayWindow)

        overlay.close()

        #expect(closedCount == 0)
        #expect(window.delegate == nil)
        #expect(!window.isVisible)
        #expect(!overlay.hasDisplayWindow)
    }

    @Test("Inactive content hides the standalone window until it is active again", .tags(.capture))
    func contentActivityTogglesVisibility() {
        let overlay = OverlayManager()
        defer { overlay.close() }
        overlay.createDisplayWindow(contentSize: Self.size)
        overlay.show()
        #expect(overlay.isDisplayWindowVisible)

        overlay.setContentActive(false)
        #expect(overlay.hasDisplayWindow)
        #expect(!overlay.isDisplayWindowVisible)

        overlay.setContentActive(true)
        #expect(overlay.isDisplayWindowVisible)
    }

    @Test("Resizing the standalone window resizes the video layer", .tags(.capture))
    func resizeUpdatesVideoLayer() throws {
        let overlay = OverlayManager()
        defer { overlay.close() }
        overlay.createDisplayWindow(contentSize: Self.size)
        overlay.setContentWidthRatio(0.5)
        let window = try #require(overlay.testingDisplayWindow)

        window.setContentSize(NSSize(width: 800, height: 450))

        let layer = try #require(
            window.contentView?.layer?.sublayers?.first { $0 is AVSampleBufferDisplayLayer }
        )
        #expect(layer.frame.size == CGSize(width: 1600, height: 450))
    }

    @Test("The overlay hides while its target window is gone and follows it when it returns", .tags(.capture))
    func overlayFollowsTargetExistence() throws {
        let original = NSRect(x: 100, y: 100, width: 640, height: 360)
        let moved = NSRect(x: 150, y: 120, width: 800, height: 450)
        var targetFrame: NSRect? = original
        let overlay = OverlayManager(windowFrameProvider: { _ in targetFrame })
        defer { overlay.close() }
        overlay.createOverlayOnWindow(windowID: 1)
        overlay.show()
        let window = try #require(overlay.testingDisplayWindow)
        #expect(!window.isReleasedWhenClosed)
        #expect(window.isVisible)

        targetFrame = nil
        overlay.updateOverlayPosition()
        #expect(overlay.hasDisplayWindow)
        #expect(!window.isVisible)

        // Active content alone does not show an overlay that has no target.
        overlay.setContentActive(true)
        #expect(!window.isVisible)

        // Nor does the target's return while the content is inactive.
        overlay.setContentActive(false)
        targetFrame = moved
        overlay.updateOverlayPosition()
        #expect(!window.isVisible)

        overlay.setContentActive(true)
        #expect(window.isVisible)
        #expect(window.frame == moved)
    }
}
