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

struct TrackedWindowInfo: Equatable {
    let frame: NSRect
    let layer: Int
    let isOnScreen: Bool
    var isOverlayAbove = false
}

class OverlayManager {
    private var displayWindow: NSWindow?
    private var displayView: NSView?
    private var trackingTimer: Timer?
    private var workspaceActivationObserver: NSObjectProtocol?
    private var trackedWindowID: CGWindowID?
    /// False while the captured content is hidden or minimized; the window stays hidden meanwhile.
    private var isContentActive = true
    private let windowInfoProvider: (CGWindowID, Int?) -> TrackedWindowInfo?
    private let windowOrderer: (NSWindow, CGWindowID) -> Void
    private let displayWindowDelegate = DisplayWindowDelegate()

    /// Called when the user closes the standalone window. Not called by `close()`.
    var onDisplayWindowClosed: (() -> Void)?

    /// Content / buffer size ratios — used to expand layer so black padding is clipped
    private var contentWidthRatio: CGFloat = 1.0
    private var contentHeightRatio: CGFloat = 1.0

    // AVSampleBufferDisplayLayer for vsync'd, timed frame presentation
    private var sampleBufferLayer: AVSampleBufferDisplayLayer?
    private var sampleBufferRenderer: AVSampleBufferVideoRenderer?
    private var receiverPresenter: AnyObject?
    private var presentationError: String?
    private var pacing = FramePacing()
    private(set) var processingDropCount = 0
    private var rejectedCount = 0

    var presentationDropCount: Int {
        if #available(macOS 27.0, *), let presenter = receiverPresenter as? ReceiverFramePresenter {
            return rejectedCount + presenter.evictionCount
        }
        return rejectedCount
    }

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

    init(
        windowInfoProvider: @escaping (CGWindowID, Int?) -> TrackedWindowInfo? = {
            OverlayManager.windowInfo(for: $0, overlayWindowNumber: $1)
        },
        windowOrderer: @escaping (NSWindow, CGWindowID) -> Void = { window, targetID in
            window.order(.above, relativeTo: Int(targetID))
        }
    ) {
        self.windowInfoProvider = windowInfoProvider
        self.windowOrderer = windowOrderer
        displayWindowDelegate.onWillClose = { [weak self] window in
            self?.displayWindowWillClose(window)
        }
        displayWindowDelegate.onDidResize = { [weak self] window in
            self?.displayWindowDidResize(window)
        }
    }

    /// Convenience initializer for tests that only stub the tracked window's frame.
    convenience init(windowFrameProvider: @escaping (CGWindowID) -> NSRect?) {
        self.init(
            windowInfoProvider: { windowID, _ in
                windowFrameProvider(windowID).map { TrackedWindowInfo(frame: $0, layer: 0, isOnScreen: true) }
            },
            windowOrderer: { window, _ in window.orderFront(nil) }
        )
    }

    // MARK: - Inspection

    var hasDisplayWindow: Bool { displayWindow != nil }
    var isDisplayWindowVisible: Bool { displayWindow?.isVisible ?? false }
    var testingDisplayWindow: NSWindow? { displayWindow }

    // MARK: - Overlay Mode (tracks a target window)

    @discardableResult
    func createOverlayOnWindow(windowID: CGWindowID) -> Bool {
        close()
        trackedWindowID = windowID

        guard let info = windowInfoProvider(windowID, nil) else {
            print("   ❌ Could not find window \(windowID) to overlay")
            trackedWindowID = nil
            return false
        }

        let window = NSWindow(
            contentRect: info.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )

        window.isReleasedWhenClosed = false
        window.level = NSWindow.Level(rawValue: info.layer)
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let view = NSView(frame: NSRect(origin: .zero, size: info.frame.size))
        view.wantsLayer = true

        window.contentView = view
        self.displayWindow = window
        self.displayView = view

        setupSampleBufferLayer(in: view)
        setupDebugOverlay()
        startTrackingWindow()
        return true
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
            receiverPresenter = ReceiverFramePresenter(
                renderer: layer.sampleBufferRenderer,
                onRecovery: { [weak self] in self?.pacing = FramePacing() }
            ) { [weak self] message in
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
        if trackedWindowID != nil {
            updateOverlayPosition()
        } else {
            displayWindow?.orderFront(nil)
        }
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
            resetPresentation()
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

    /// Sets the content-to-buffer width ratio to clip right-edge black padding.
    func setContentWidthRatio(_ ratio: CGFloat) {
        guard ratio > 0, ratio <= 1.0 else { return }
        contentWidthRatio = ratio
        updateSampleBufferLayerFrame()
    }

    /// Sets both width and height content-to-buffer ratios to clip right/bottom black padding.
    func setContentSizeRatio(width: CGFloat, height: CGFloat) {
        guard width > 0, width <= 1.0, height > 0, height <= 1.0 else { return }
        contentHeightRatio = height
        setContentWidthRatio(width)
    }

    /// Sizes the sample buffer layer so content fills the view and black padding overflows.
    private func updateSampleBufferLayerFrame() {
        guard let view = displayView, let layer = sampleBufferLayer else { return }
        let viewSize = view.bounds.size
        guard viewSize.width > 0, viewSize.height > 0 else { return }

        let expandedWidth = contentWidthRatio < 1.0 ? viewSize.width / contentWidthRatio : viewSize.width
        let expandedHeight = contentHeightRatio < 1.0 ? viewSize.height / contentHeightRatio : viewSize.height
        // SCStream aligns content to top-left; in bottom-left CALayer coordinates, anchor top edge
        // at viewSize.height so any bottom padding overflows below y = 0 and is clipped.
        let originY = viewSize.height - expandedHeight

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.frame = CGRect(x: 0, y: originY, width: expandedWidth, height: expandedHeight)
        CATransaction.commit()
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

    /// Submit one input's outputs together so they share a single clock reading.
    func enqueueBatch(_ buffers: [CVPixelBuffer], sourcePTS: CMTime, fps: Int) -> Int {
        guard isContentActive, sampleBufferRenderer != nil else { return 0 }
        let batch = pacing.schedule(
            now: currentTimebaseTime.seconds, sourcePTS: sourcePTS, fps: fps, count: buffers.count
        )
        if batch.requiresFlush { flushRenderer() }
        let kept = buffers.suffix(batch.timestamps.count)
        processingDropCount += buffers.count - kept.count
        var submitted = 0
        for (buffer, timestamp) in zip(kept, batch.timestamps) {
            if enqueueBuffer(buffer, timestamp: timestamp) { submitted += 1 }
        }
        return submitted
    }

    private func enqueueBuffer(_ pixelBuffer: CVPixelBuffer, timestamp: CMTime) -> Bool {
        guard let renderer = sampleBufferRenderer,
              let sampleBuffer = Self.createSampleBuffer(from: pixelBuffer, timestamp: timestamp)
        else {
            rejectedCount += 1
            return false
        }
        if #available(macOS 27.0, *), let presenter = receiverPresenter as? ReceiverFramePresenter {
            presenter.enqueue(sampleBuffer)
        } else if renderer.isReadyForMoreMediaData {
            renderer.enqueue(sampleBuffer)
        } else {
            rejectedCount += 1
            return false
        }
        return true
    }

    private func flushRenderer() {
        if #available(macOS 27.0, *), let presenter = receiverPresenter as? ReceiverFramePresenter {
            presenter.flush()
        } else {
            sampleBufferRenderer?.flush()
        }
    }

    func resetPresentation() {
        pacing = FramePacing()
        flushRenderer()
    }

    @discardableResult
    func displayBufferImmediate(_ pixelBuffer: CVPixelBuffer) -> Bool {
        guard isContentActive, sampleBufferRenderer != nil else { return false }
        resetPresentation()
        return enqueueBuffer(pixelBuffer, timestamp: currentTimebaseTime)
    }

    // MARK: - Debug HUD

    func updateDebugInfo(
        fps: Double,
        sourceFPS: Double,
        captureDrops: Int,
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
            String(format: " Input: %.0f → Submitted: %.0f FPS ", sourceFPS, fps),
            " \(presentationError ?? status) ",
            " Capture: \(Int(captureRes.width))x\(Int(captureRes.height)) ",
        ]
        if let proc = processingRes {
            lines.append(" Process: \(Int(proc.width))x\(Int(proc.height)) ")
        }
        lines.append(" \(mode) ")
        lines.append(" Drops · Capture \(captureDrops) · Processing \(processingDropCount) · Queue \(presentationDropCount) ")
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
        pacing = FramePacing()
        processingDropCount = 0
        rejectedCount = 0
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
        contentHeightRatio = 1.0
    }

    // MARK: - Window Tracking

    private func startTrackingWindow() {
        // Keep following the game while a menu is tracking on the main run loop.
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateOverlayPosition()
            }
        }
        trackingTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        workspaceActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateOverlayPosition()
            }
        }
    }

    private func stopTrackingWindow() {
        trackingTimer?.invalidate()
        trackingTimer = nil
        if let observer = workspaceActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            workspaceActivationObserver = nil
        }
    }

    /// Follows the tracked window's frame, layer, Space visibility, and relative z-order.
    func updateOverlayPosition() {
        guard let windowID = trackedWindowID, let displayWindow else { return }
        guard isContentActive else { return }
        let overlayNumber = displayWindow.isVisible ? displayWindow.windowNumber : nil
        guard let info = windowInfoProvider(windowID, overlayNumber), info.isOnScreen else {
            if displayWindow.isVisible { displayWindow.orderOut(nil) }
            return
        }

        if displayWindow.frame != info.frame {
            displayWindow.setFrame(info.frame, display: true)
            displayView?.frame = NSRect(origin: .zero, size: info.frame.size)
            updateSampleBufferLayerFrame()
        }

        let targetLevel = NSWindow.Level(rawValue: info.layer)
        let levelChanged = displayWindow.level != targetLevel
        if levelChanged {
            displayWindow.level = targetLevel
        }
        if levelChanged || !displayWindow.isVisible || !info.isOverlayAbove {
            windowOrderer(displayWindow, windowID)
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

    static func windowInfo(for windowID: CGWindowID, overlayWindowNumber: Int? = nil) -> TrackedWindowInfo? {
        // Get bounds and stacking order from the same WindowServer snapshot. The target
        // is last in the front-to-back list when requesting it and the windows above it.
        var options: CGWindowListOption = .optionIncludingWindow
        if overlayWindowNumber != nil { options.insert(.optionOnScreenAboveWindow) }
        guard let windowList = CGWindowListCopyWindowInfo(options, windowID) as? [[CFString: Any]],
              let windowInfo = windowList.last,
              windowInfo[kCGWindowNumber] as? Int == Int(windowID),
              let boundsDict = windowInfo[kCGWindowBounds] as? [String: CGFloat]
        else { return nil }

        let x = boundsDict["X"] ?? 0
        let y = boundsDict["Y"] ?? 0
        let width = boundsDict["Width"] ?? 0
        let height = boundsDict["Height"] ?? 0

        // Quartz window coordinates originate at the primary screen's top-left corner.
        let screenHeight = NSScreen.screens.first?.frame.height ?? NSScreen.main?.frame.height ?? 0
        let appKitY = screenHeight - y - height

        let layer = windowInfo[kCGWindowLayer] as? Int ?? 0
        let isOnScreen = (windowInfo[kCGWindowIsOnscreen] as? Bool) ?? false

        return TrackedWindowInfo(
            frame: NSRect(x: x, y: appKitY, width: width, height: height),
            layer: layer,
            isOnScreen: isOnScreen,
            isOverlayAbove: overlayWindowNumber.map {
                isOverlayAbove($0, target: windowInfo, windowsAbove: windowList.dropLast())
            } ?? false
        )
    }

    static func windowFrame(for windowID: CGWindowID) -> NSRect? {
        windowInfo(for: windowID)?.frame
    }

    /// AppKit orders above a window and its children as a group. Reordering cannot
    /// put the overlay between them. Stop at the first visible window from another app.
    static func isOverlayAbove(
        _ overlayNumber: Int, target: [CFString: Any], windowsAbove: ArraySlice<[CFString: Any]>
    ) -> Bool {
        let owner = target[kCGWindowOwnerPID] as? Int
        let layer = target[kCGWindowLayer] as? Int
        for info in windowsAbove.reversed() {
            guard info[kCGWindowLayer] as? Int == layer,
                  (info[kCGWindowAlpha] as? Double ?? 0) > 0 else { continue }
            if info[kCGWindowNumber] as? Int == overlayNumber { return true }
            if let owner, info[kCGWindowOwnerPID] as? Int == owner { continue }
            return false
        }
        return false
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
