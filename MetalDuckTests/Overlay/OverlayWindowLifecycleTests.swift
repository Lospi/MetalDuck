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

    @Test("The overlay matches target layer, orders relative to target, and hides when off screen", .tags(.capture))
    func overlayTracksLayerRelativeOrderAndScreenVisibility() throws {
        var info: TrackedWindowInfo? = TrackedWindowInfo(
            frame: NSRect(x: 0, y: 0, width: 1280, height: 720),
            layer: 0,
            isOnScreen: true
        )
        var orderedTargets: [CGWindowID] = []

        let overlay = OverlayManager(
            windowInfoProvider: { _, _ in info },
            windowOrderer: { window, targetID in
                orderedTargets.append(targetID)
                window.orderFront(nil)
            }
        )
        defer { overlay.close() }

        #expect(overlay.createOverlayOnWindow(windowID: 2687))
        overlay.show()
        let window = try #require(overlay.testingDisplayWindow)
        #expect(window.level == .normal, "Overlay must match the target window's layer instead of floating above all apps.")
        #expect(orderedTargets == [2687])
        #expect(window.isVisible)

        // When another app is focused above both, our overlay is still directly above the target: no reorder.
        info?.isOverlayAbove = true
        overlay.updateOverlayPosition()
        #expect(orderedTargets == [2687])

        // When the user clicks the game, it rises above our overlay: reorder immediately above target.
        info?.isOverlayAbove = false
        overlay.updateOverlayPosition()
        #expect(orderedTargets == [2687, 2687])

        // When the target moves to another Space or is minimized (isOnScreen == false), hide the overlay.
        info = TrackedWindowInfo(frame: NSRect(x: 0, y: 0, width: 1280, height: 720), layer: 0, isOnScreen: false)
        overlay.updateOverlayPosition()
        #expect(!window.isVisible)

        // Returning to screen restores visibility and follows any new size/layer.
        info = TrackedWindowInfo(frame: NSRect(x: 0, y: 0, width: 1800, height: 1030), layer: 0, isOnScreen: true)
        overlay.updateOverlayPosition()
        #expect(window.isVisible)
        #expect(window.frame == NSRect(x: 0, y: 0, width: 1800, height: 1030))
        #expect(orderedTargets == [2687, 2687, 2687])
    }

    @Test("The overlay can sit above the game's child windows but must stay below other apps", .tags(.capture))
    func overlayWindowOrder() {
        func window(_ id: Int, owner: Int, layer: Int = 0, alpha: Double = 1) -> [CFString: Any] {
            [kCGWindowNumber: id, kCGWindowOwnerPID: owner, kCGWindowLayer: layer, kCGWindowAlpha: alpha]
        }
        let target = window(1, owner: 10)
        let child = window(2, owner: 10)
        let overlay = window(3, owner: 20)
        let other = window(4, owner: 30)
        let transparent = window(5, owner: 30, alpha: 0)
        let floating = window(6, owner: 30, layer: 3)

        func correctlyOrdered(_ windows: [[CFString: Any]]) -> Bool {
            OverlayManager.isOverlayAbove(3, target: target, windowsAbove: windows[...])
        }
        #expect(correctlyOrdered([overlay]))
        #expect(correctlyOrdered([other, overlay, child]))
        #expect(correctlyOrdered([overlay, transparent, floating, child]))
        #expect(correctlyOrdered([overlay, other, child]) == false)
        #expect(correctlyOrdered([child]) == false)
        #expect(correctlyOrdered([]) == false)
    }

    @Test("Content height ratio clips bottom padding cleanly", .tags(.capture))
    func contentHeightRatioClipsBottomPadding() throws {
        let overlay = OverlayManager()
        defer { overlay.close() }
        overlay.createDisplayWindow(contentSize: CGSize(width: 800, height: 450))
        overlay.setContentSizeRatio(width: 0.8, height: 0.5)

        let window = try #require(overlay.testingDisplayWindow)
        let layer = try #require(
            window.contentView?.layer?.sublayers?.first { $0 is AVSampleBufferDisplayLayer }
        )
        #expect(layer.frame == CGRect(x: 0, y: -450, width: 1000, height: 900))
    }
}
