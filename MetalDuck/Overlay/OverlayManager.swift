//
//  OverlayManager.swift
//  MetalDuck
//
//  Created by Roberto Camargo on 07/11/25.
//

import Foundation
import AppKit
import AVFoundation
import CoreVideo
import CoreMedia
import QuartzCore

class OverlayManager {
    private var displayWindow: NSWindow?
    private var displayView: NSView?
    private var trackingTimer: Timer?
    private var trackedWindowID: CGWindowID?
    /// False while the captured content is hidden or minimized; the window stays hidden meanwhile.
    private var isContentActive = true
    private let windowFrameProvider: (CGWindowID) -> NSRect?
    private let displayWindowDelegate = DisplayWindowDelegate()

    /// Called when the user closes the standalone window. Not called by `close()`.
    var onDisplayWindowClosed: (() -> Void)?

    /// Content width / buffer width ratio — used to expand layer so black padding is clipped
    private var contentWidthRatio: CGFloat = 1.0

    // AVSampleBufferDisplayLayer for vsync'd, timed frame presentation
    private var sampleBufferLayer: AVSampleBufferDisplayLayer?
    private var sampleBufferRenderer: AVSampleBufferVideoRenderer?
    private var receiverPresenter: AnyObject?
    private var presentationError: String?

    // Debug HUD
    private var debugTextField: NSTextField?
    private var performanceMetricsTask: Task<Void, Never>?
    private var latestPerformanceMetrics: VideoPerformanceSummary?
    private var lastDebugLines: [String] = []
    private var lastDebugIsError = false
    var showDebugOverlay = true {
        didSet {
            if showDebugOverlay {
                if debugTextField == nil { setupDebugOverlay() }
            } else {
                performanceMetricsTask?.cancel()
                performanceMetricsTask = nil
                latestPerformanceMetrics = nil
                lastDebugLines = []
                lastDebugIsError = false
                debugTextField?.removeFromSuperview()
                debugTextField = nil
            }
        }
    }

    /// `windowFrameProvider` looks up the tracked window's frame; tests replace it.
    init(windowFrameProvider: @escaping (CGWindowID) -> NSRect? = { OverlayManager.windowFrame(for: $0) }) {
        self.windowFrameProvider = windowFrameProvider
        displayWindowDelegate.onWillClose = { [weak self] window in
            self?.displayWindowWillClose(window)
        }
        displayWindowDelegate.onDidResize = { [weak self] window in
            self?.displayWindowDidResize(window)
        }
    }

    // MARK: - Inspection

    var hasDisplayWindow: Bool { displayWindow != nil }
    var isDisplayWindowVisible: Bool { displayWindow?.isVisible ?? false }
    var testingDisplayWindow: NSWindow? { displayWindow }

    // MARK: - Overlay Mode (tracks a target window)

    func createOverlayOnWindow(windowID: CGWindowID) {
        close()
        trackedWindowID = windowID

        guard let frame = windowFrameProvider(windowID) else {
            print("   ❌ Could not find window \(windowID) to overlay")
            return
        }

        let window = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )

        window.isReleasedWhenClosed = false
        window.level = .floating
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let view = NSView(frame: NSRect(origin: .zero, size: frame.size))
        view.wantsLayer = true

        window.contentView = view
        self.displayWindow = window
        self.displayView = view

        setupSampleBufferLayer(in: view)
        setupDebugOverlay()
        startTrackingWindow()
    }

    // MARK: - Standalone Window Mode

    func createDisplayWindow(contentSize: CGSize) {
        close()
        trackedWindowID = nil

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: contentSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )

        // ARC owns the window; AppKit's extra release on close would over-release it.
        window.isReleasedWhenClosed = false
        window.delegate = displayWindowDelegate
        window.title = "MetalDuck"
        window.backgroundColor = .black
        window.isOpaque = true
        window.minSize = NSSize(width: 320, height: 240)
        window.center()

        let view = NSView(frame: NSRect(origin: .zero, size: contentSize))
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.black.cgColor

        window.contentView = view
        self.displayWindow = window
        self.displayView = view

        setupSampleBufferLayer(in: view)
        setupDebugOverlay()
    }

    // MARK: - AVSampleBufferDisplayLayer Setup

    private func setupSampleBufferLayer(in view: NSView) {
        view.layer?.masksToBounds = true

        let layer = AVSampleBufferDisplayLayer()
        layer.videoGravity = .resize
        layer.frame = view.bounds

        if #available(macOS 27.0, *) {
            receiverPresenter = ReceiverFramePresenter(renderer: layer.sampleBufferRenderer) { [weak self] message in
                self?.presentationError = "Display failed: \(message). Restart capture."
                print("Video receiver failed: \(message)")
            }
        } else {
            // Create a timebase synced to the host clock at real-time rate
            var timebase: CMTimebase?
            CMTimebaseCreateWithSourceClock(
                allocator: kCFAllocatorDefault,
                sourceClock: CMClockGetHostTimeClock(),
                timebaseOut: &timebase
            )
            if let timebase {
                layer.controlTimebase = timebase
                CMTimebaseSetTime(timebase, time: .zero)
                CMTimebaseSetRate(timebase, rate: 1.0)
            }
        }

        view.layer?.addSublayer(layer)
        self.sampleBufferLayer = layer
        self.sampleBufferRenderer = layer.sampleBufferRenderer
    }

    // MARK: - Display

    func show() {
        displayWindow?.orderFront(nil)
    }

    func hide() {
        stopTrackingWindow()
        displayWindow?.orderOut(nil)
    }

    /// Hides the display while the captured content is off screen and restores it afterwards.
    /// The renderer is kept, so frames continue where they left off.
    func setContentActive(_ isActive: Bool) {
        isContentActive = isActive
        guard let displayWindow else { return }

        if !isActive {
            displayWindow.orderOut(nil)
        } else if trackedWindowID != nil {
            updateOverlayPosition()
        } else {
            showDisplayWindowIfHidden()
        }
    }

    /// Leaves an already visible window where it is, so repeated calls never raise it, and leaves
    /// a window the user minimized in the Dock.
    private func showDisplayWindowIfHidden() {
        guard let displayWindow, !displayWindow.isVisible, !displayWindow.isMiniaturized else { return }
        displayWindow.orderFront(nil)
    }

    // MARK: - Standalone Window Events

    private func displayWindowWillClose(_ window: NSWindow) {
        guard window === displayWindow else { return }
        window.delegate = nil
        // Drop the closed window now so nothing can bring it back before `close()` runs.
        displayWindow = nil
        onDisplayWindowClosed?()
    }

    private func displayWindowDidResize(_ window: NSWindow) {
        guard window === displayWindow else { return }
        // The window has already resized its content view; only the video layer needs to follow,
        // without the implicit animation that would make it lag behind the window edge.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        updateSampleBufferLayerFrame()
        CATransaction.commit()
    }

    /// Call once after the first frame to set the content-to-buffer width ratio.
    func setContentWidthRatio(_ ratio: CGFloat) {
        guard ratio > 0, ratio <= 1.0 else { return }
        contentWidthRatio = ratio
        updateSampleBufferLayerFrame()
    }

    /// Sizes the sample buffer layer so content fills the view and black padding overflows.
    private func updateSampleBufferLayerFrame() {
        guard let view = displayView, let layer = sampleBufferLayer else { return }
        let viewSize = view.bounds.size
        guard viewSize.width > 0, viewSize.height > 0 else { return }

        if contentWidthRatio < 1.0 {
            // Expand layer width so content pixels map exactly to the view width
            let expandedWidth = viewSize.width / contentWidthRatio
            layer.frame = CGRect(x: 0, y: 0, width: expandedWidth, height: viewSize.height)
        } else {
            layer.frame = CGRect(origin: .zero, size: viewSize)
        }
    }

    /// Current time on the display layer's timebase.
    private var currentTimebaseTime: CMTime {
        if #available(macOS 27.0, *), let presenter = receiverPresenter as? ReceiverFramePresenter {
            return presenter.currentTime
        }
        guard let timebase = sampleBufferLayer?.controlTimebase else {
            return CMTime(seconds: CACurrentMediaTime(), preferredTimescale: 600)
        }
        return CMTimebaseGetTime(timebase)
    }

    /// Enqueue a CVPixelBuffer for timed presentation.
    /// `offset` is seconds from now when this frame should be displayed.
    func enqueueBuffer(_ pixelBuffer: CVPixelBuffer, offsetFromNow: Double) {
        guard let renderer = sampleBufferRenderer else { return }
        let pts = CMTimeAdd(currentTimebaseTime, CMTime(seconds: offsetFromNow, preferredTimescale: 600))
        guard let sampleBuffer = Self.createSampleBuffer(from: pixelBuffer, timestamp: pts) else { return }

        if #available(macOS 27.0, *), let presenter = receiverPresenter as? ReceiverFramePresenter {
            presenter.enqueue(sampleBuffer)
        } else if renderer.isReadyForMoreMediaData {
            renderer.enqueue(sampleBuffer)
        }
    }

    /// Flush pending frames and enqueue immediately (for passthrough / non-timed display).
    func displayBufferImmediate(_ pixelBuffer: CVPixelBuffer) {
        guard let renderer = sampleBufferRenderer else { return }
        if #available(macOS 27.0, *), let presenter = receiverPresenter as? ReceiverFramePresenter {
            presenter.flush()
        } else {
            renderer.flush()
        }

        let pts = currentTimebaseTime
        guard let sampleBuffer = Self.createSampleBuffer(from: pixelBuffer, timestamp: pts) else { return }

        if #available(macOS 27.0, *), let presenter = receiverPresenter as? ReceiverFramePresenter {
            presenter.enqueue(sampleBuffer)
        } else if renderer.isReadyForMoreMediaData {
            renderer.enqueue(sampleBuffer)
        }
    }

    // MARK: - Debug HUD

    func updateDebugInfo(
        fps: Double,
        sourceFPS: Double,
        effectiveCaptureFPS: Int,
        autoCaptureFPS: Bool,
        estimatedGameFPS: Int?,
        status: String,
        captureRes: CGSize,
        processingRes: CGSize?,
        mode: String
    ) {
        guard showDebugOverlay, debugTextField != nil else { return }

        let captureLine: String
        if autoCaptureFPS {
            let estimate = estimatedGameFPS.map { "game ~\($0)" } ?? "estimating"
            captureLine = " Auto Capture: \(effectiveCaptureFPS) FPS (\(estimate)) "
        } else {
            captureLine = " Capture: \(effectiveCaptureFPS) FPS "
        }

        var lines = [
            captureLine,
            String(format: " Delivered: %.0f → Display: %.0f FPS ", sourceFPS, fps),
            " \(presentationError ?? status) ",
            " Capture: \(Int(captureRes.width))x\(Int(captureRes.height)) ",
        ]
        if let proc = processingRes {
            lines.append(" Process: \(Int(proc.width))x\(Int(proc.height)) ")
        }
        lines.append(" \(mode) ")
        lastDebugLines = lines
        lastDebugIsError = presentationError != nil || status.contains("unsupported")
        renderDebugHUD()
        refreshVideoPerformanceMetrics()
    }

    private func renderDebugHUD() {
        guard showDebugOverlay, let debugTextField, !lastDebugLines.isEmpty else { return }

        var lines = lastDebugLines
        if let metrics = latestPerformanceMetrics {
            lines.append(metrics.hudLine)
        }
        debugTextField.stringValue = lines.joined(separator: "\n")
        // Red text when resolution is unsupported or presentation fails
        debugTextField.textColor = lastDebugIsError ? .systemRed : .white
    }

    private func refreshVideoPerformanceMetrics() {
        guard showDebugOverlay,
              performanceMetricsTask == nil,
              let renderer = sampleBufferRenderer
        else { return }

        performanceMetricsTask = Task { [weak self] in
            defer {
                if self?.sampleBufferRenderer === renderer {
                    self?.performanceMetricsTask = nil
                }
            }
            let metrics = await renderer.videoPerformanceMetrics
            guard !Task.isCancelled,
                  let self,
                  self.showDebugOverlay,
                  self.sampleBufferRenderer === renderer
            else { return }

            self.latestPerformanceMetrics = metrics.map(VideoPerformanceSummary.init)
            self.renderDebugHUD()
        }
    }

    private func setupDebugOverlay() {
        guard showDebugOverlay, let view = displayView else { return }

        let hudView = NSTextField(labelWithString: "MetalDuck")
        hudView.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .medium)
        hudView.textColor = .white
        hudView.backgroundColor = NSColor(white: 0, alpha: 0.6)
        hudView.isBezeled = false
        hudView.isEditable = false
        hudView.drawsBackground = true
        hudView.maximumNumberOfLines = 8
        hudView.translatesAutoresizingMaskIntoConstraints = false

        view.addSubview(hudView)
        NSLayoutConstraint.activate([
            hudView.topAnchor.constraint(equalTo: view.topAnchor, constant: 8),
            hudView.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
        ])

        self.debugTextField = hudView
    }

    // MARK: - Cleanup

    func close() {
        stopTrackingWindow()
        if #available(macOS 27.0, *), let presenter = receiverPresenter as? ReceiverFramePresenter {
            presenter.stop()
        } else {
            sampleBufferRenderer?.flush()
        }
        performanceMetricsTask?.cancel()
        performanceMetricsTask = nil
        latestPerformanceMetrics = nil
        lastDebugLines = []
        lastDebugIsError = false
        receiverPresenter = nil
        presentationError = nil
        sampleBufferLayer?.removeFromSuperlayer()
        sampleBufferLayer = nil
        sampleBufferRenderer = nil
        debugTextField?.removeFromSuperview()
        debugTextField = nil
        displayWindow?.delegate = nil
        displayWindow?.orderOut(nil)
        displayWindow = nil
        displayView = nil
        trackedWindowID = nil
        isContentActive = true
        contentWidthRatio = 1.0
    }

    // MARK: - Window Tracking

    private func startTrackingWindow() {
        // Scheduled on the main run loop, so the callback is already on the main actor.
        trackingTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateOverlayPosition()
            }
        }
    }

    private func stopTrackingWindow() {
        trackingTimer?.invalidate()
        trackingTimer = nil
    }

    /// Follows the tracked window, hiding the overlay while that window does not exist.
    func updateOverlayPosition() {
        guard let windowID = trackedWindowID else { return }
        guard let frame = windowFrameProvider(windowID) else {
            displayWindow?.orderOut(nil)
            return
        }

        if displayWindow?.frame != frame {
            displayWindow?.setFrame(frame, display: false)
            displayView?.frame = NSRect(origin: .zero, size: frame.size)
            updateSampleBufferLayerFrame()
        }

        if isContentActive {
            showDisplayWindowIfHidden()
        }
    }

    // MARK: - Helpers

    /// Creates a CMSampleBuffer wrapping a CVPixelBuffer with a presentation timestamp.
    private static func createSampleBuffer(from pixelBuffer: CVPixelBuffer, timestamp: CMTime) -> CMSampleBuffer? {
        var formatDescription: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDescription
        )
        guard let format = formatDescription else { return nil }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: timestamp,
            decodeTimeStamp: .invalid
        )

        var sampleBuffer: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: format,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        return sampleBuffer
    }

    static func windowFrame(for windowID: CGWindowID) -> NSRect? {
        guard let windowList = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[CFString: Any]],
              let windowInfo = windowList.first,
              let boundsDict = windowInfo[kCGWindowBounds] as? [String: CGFloat]
        else { return nil }

        let x = boundsDict["X"] ?? 0
        let y = boundsDict["Y"] ?? 0
        let width = boundsDict["Width"] ?? 0
        let height = boundsDict["Height"] ?? 0

        let screenHeight = NSScreen.main?.frame.height ?? 0
        let appKitY = screenHeight - y - height

        return NSRect(x: x, y: appKitY, width: width, height: height)
    }
}

/// Forwards the standalone window's delegate callbacks, since `OverlayManager` is not an `NSObject`.
private final class DisplayWindowDelegate: NSObject, NSWindowDelegate {
    var onWillClose: ((NSWindow) -> Void)?
    var onDidResize: ((NSWindow) -> Void)?

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        onWillClose?(window)
    }

    func windowDidResize(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        onDidResize?(window)
    }
}
