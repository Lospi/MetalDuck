//
//  AppCoordinator.swift
//  MetalDuck
//
//  Created by Roberto Camargo on 07/11/25.
//

import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit
import Sparkle

@MainActor
@Observable
class AppCoordinator {
    static let shared = AppCoordinator()

    var appState = AppState()
    var captureSettings = CaptureSettings() {
        didSet {
            // Choosing a target in Preferences replaces whatever was picked in the system picker.
            if captureSettings.targetWindowID != oldValue.targetWindowID
                || captureSettings.targetDisplayID != oldValue.targetDisplayID {
                pickedFilter = nil
                pendingPickedFilter = nil
            }
            settingsStore.save(captureSettings)
        }
    }
    var upscaleSettings = UpscaleSettings() {
        didSet { settingsStore.save(upscaleSettings) }
    }
    private let settingsStore: SettingsStore
    private let captureManagerFactory: (CaptureSettings) -> any CaptureManaging
    @ObservationIgnored private var errorPresenter: (String) -> Void

    private var videoToolboxUpscaler: VideoToolboxUpscaler?
    private(set) var overlayManager: OverlayManager?
    private var captureManager: (any CaptureManaging)?
    private var contentPicker: ContentPickerController?
    /// Content chosen in the system picker. Used for every start until the Preferences target changes.
    private var pickedFilter: SCContentFilter?
    /// Content picked while a session was running, starting or stopping. Started once that settles.
    private var pendingPickedFilter: SCContentFilter?
    /// Set when settings that need a restart changed while a capture was still starting.
    private var restartAfterStart = false
    /// False while ScreenCaptureKit reports that the captured content is gone.
    private var isStreamActive = true
    /// Invalidate a suspended interpolation and seed a fresh pair on resume.
    private var needsNewPair = false
    private var menuBarController: MenuBarController?
    private var captureTask: Task<Void, Never>?
    private let updaterDelegate = UpdaterDelegate()
    private var updaterController: SPUStandardUpdaterController?

    private(set) var interpolator: RealTimeFrameInterpolation?

    private var frameCount = 0
    private var lastFPSTime = Date()
    private var interpolatedFrameCount = 0
    private var passthroughFrameCount = 0
    private var sourceFrameCount = 0
    private var currentSourceFPS: Double = 0
    private var lastContentWidthRatio: CGFloat?
    private var lastContentHeightRatio: CGFloat?
    private var activeProcessingResolution: ProcessingResolution?
    private var activeSpatialUpscaleEnabled: Bool?
    private var interpolationUnsupported = false
    private var throughputMonitor = InterpolationThroughputMonitor()
    /// Set when this session lowered the resolution because interpolation was too slow.
    private var throughputStepDownNote: String?
    private var effectiveCaptureFrameRate = 60
    private var frameRateEstimator = FrameRateEstimator(initialFrameRate: 60)

    /// The app's coordinator, with the menu bar item, updater and menu notifications attached.
    convenience init() {
        self.init(
            settingsStore: SettingsStore(),
            overlayManager: OverlayManager(),
            captureManagerFactory: { ScreenCaptureManager(settings: $0) },
            errorPresenter: { _ in }
        )
        errorPresenter = { [weak self] message in
            self?.menuBarController?.presentError(message)
        }
        setupComponents()
        setupNotifications()
    }

    /// Only the capture pipeline, with no app-wide side effects. Tests use this directly.
    init(
        settingsStore: SettingsStore,
        overlayManager: OverlayManager,
        captureManagerFactory: @escaping (CaptureSettings) -> any CaptureManaging,
        errorPresenter: @escaping (String) -> Void
    ) {
        self.settingsStore = settingsStore
        self.captureManagerFactory = captureManagerFactory
        self.errorPresenter = errorPresenter
        self.overlayManager = overlayManager
        captureSettings = settingsStore.loadCaptureSettings()
        upscaleSettings = settingsStore.loadUpscaleSettings()
        overlayManager.showDebugOverlay = settingsStore.showDebugHUD
        overlayManager.onDisplayWindowClosed = { [weak self] in
            Task { @MainActor in
                await self?.stopCapture()
            }
        }
    }

    private func setupComponents() {
        videoToolboxUpscaler = VideoToolboxUpscaler(settings: upscaleSettings)
        let controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: updaterDelegate, userDriverDelegate: nil)
        updaterController = controller
        menuBarController = MenuBarController(appState: appState, updaterController: controller)
    }

    private func setupNotifications() {
        NotificationCenter.default.addObserver(
            forName: .startCapture,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                await self?.startCapture()
            }
        }

        NotificationCenter.default.addObserver(
            forName: .stopCapture,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                await self?.stopCapture()
            }
        }
    }

    /// Records an error and shows it to the user.
    private func reportError(_ message: String) {
        appState.setError(message)
        errorPresenter(message)
    }

    private func clearError() {
        appState.setError(nil)
        menuBarController?.refreshErrorDisplay()
    }

    func startCapture() async {
        guard !appState.isCapturing, !appState.isStarting, !appState.isStopping else { return }

        guard PermissionManager.shared.isScreenRecordingAvailable else {
            reportError(PermissionManager.screenRecordingUnavailableMessage)
            return
        }

        if !PermissionManager.shared.hasScreenRecordingPermission {
            let granted = await PermissionManager.shared.requestScreenRecordingPermission()
            if !granted {
                reportError("Screen recording permission is required")
                return
            }
        }

        clearError()

        if let pickedFilter {
            // If the previously picked window no longer exists (e.g., the game was quit),
            // prompt the picker for a new target instead of failing on a stale filter.
            if let windowID = Self.overlayWindowID(for: pickedFilter),
               OverlayManager.windowInfo(for: windowID) == nil {
                self.pickedFilter = nil
                presentPicker()
            } else {
                await beginCapture(filter: pickedFilter)
            }
        } else if captureSettings.hasTarget {
            await beginCapture(filter: nil)
        } else {
            // Nothing has been chosen yet: ask, and start once the user picks.
            presentPicker()
        }
    }

    /// Starts capturing `filter`, or the Preferences target when `filter` is nil.
    func beginCapture(filter: SCContentFilter?) async {
        // Starting the stream suspends, so a second request could otherwise slip in before
        // `isCapturing` is set and start a second, orphaned stream.
        guard appState.beginStarting() else { return }
        await startSession(filter: filter)
        await handleRequestsQueuedWhileStarting()
    }

    private func startSession(filter: SCContentFilter?) async {
        guard let overlay = overlayManager else {
            appState.cancelStarting()
            reportError("Overlay not initialized")
            return
        }

        // Match capture resolution to window size before starting capture
        await matchCaptureResolutionToWindow()
        prepareCaptureFrameRateForStart()

        let manager = captureManagerFactory(activeCaptureSettings)
        captureManager = manager
        isStreamActive = true
        needsNewPair = false

        do {
            let stream = try await manager.startCapture(
                filter: filter,
                onActivityChange: { [weak self, weak manager] isActive in
                    Task { @MainActor in
                        guard let self, let manager, self.captureManager === manager else { return }
                        self.handleStreamActivityChange(isActive)
                    }
                }
            )
            clearError()
            appState.startCapture()

            frameCount = 0
            sourceFrameCount = 0
            lastFPSTime = Date()
            lastContentWidthRatio = nil
            lastContentHeightRatio = nil
            interpolator = nil
            resetRuntimeFallbacks()

            createDisplayForCapture(overlay: overlay, filter: filter)
            if !isStreamActive {
                // The content went away while the stream was still starting.
                handleStreamActivityChange(false)
            }

            captureTask = Task { [weak self] in
                await Self.runCaptureLoop(
                    stream: stream,
                    isCurrentSession: { self?.captureManager === manager },
                    onFrame: { frame in await self?.processFrame(frame, session: manager) },
                    onError: { error in
                        self?.reportError("Capture stream error: \(error.localizedDescription)")
                    },
                    onStop: { await self?.stopCapture() }
                )
            }
        } catch {
            if captureManager === manager {
                captureManager = nil
            }
            appState.cancelStarting()
            // The picked content may no longer exist; ask again on the next start.
            // Keep a newer pick that arrived while this start was in flight.
            if filter != nil, pickedFilter === filter { pickedFilter = nil }
            reportError("Failed to start capture: \(error.localizedDescription)")
        }
    }

    /// Acts on a pick or restart request that arrived while the start was in flight.
    private func handleRequestsQueuedWhileStarting() async {
        let shouldRestart = restartAfterStart
        restartAfterStart = false

        if pendingPickedFilter != nil {
            if appState.isCapturing {
                await stopCapture()  // Starts the pending pick once teardown finishes.
            } else {
                await startPendingPick()
            }
        } else if shouldRestart {
            await restartCaptureIfNeeded()
        }
    }

    private func startPendingPick() async {
        guard let pending = pendingPickedFilter,
              !appState.isCapturing, !appState.isStarting, !appState.isStopping
        else { return }
        pendingPickedFilter = nil
        // The caller may be the old session's capture task, which is cancelled by now. An
        // unstructured task keeps that cancellation away from the new session's start.
        await Task { await self.beginCapture(filter: pending) }.value
    }

    /// Restarts a running capture so changed settings take effect.
    func restartCaptureIfNeeded() async {
        if appState.isStarting {
            restartAfterStart = true
            return
        }
        guard appState.isCapturing else { return }
        await stopCapture()
        await startCapture()
    }

    private func handleStreamActivityChange(_ isActive: Bool) {
        isStreamActive = isActive
        if !isActive {
            needsNewPair = true
            throughputMonitor.reset()
        }
        // While starting there is no display yet; `startSession` applies the state afterwards.
        guard appState.isCapturing else { return }
        overlayManager?.setContentActive(isActive)
        appState.isOverlayVisible = isActive
        appState.processingStatus = isActive ? "Capturing" : "Target window inactive"
    }

    /// Consumes a capture stream and tears down the session if the stream ends externally.
    /// Guards against cancelled tasks or stale sessions stopping a subsequently started capture.
    static func runCaptureLoop<Frame>(
        stream: AsyncThrowingStream<Frame, Error>,
        isCurrentSession: @escaping @MainActor () -> Bool,
        onFrame: @escaping @MainActor (Frame) async -> Void,
        onError: @escaping @MainActor (Error) -> Void,
        onStop: @escaping @MainActor () async -> Void
    ) async {
        do {
            for try await frame in stream {
                guard !Task.isCancelled, isCurrentSession() else { return }
                await onFrame(frame)
            }
            guard !Task.isCancelled, isCurrentSession() else { return }
            await onStop()
        } catch {
            guard !Task.isCancelled, isCurrentSession() else { return }
            onError(error)
            await onStop()
        }
    }

    func stopCapture() async {
        // Claim the stop first to prevent re-entrant calls. New starts are refused until teardown ends.
        guard appState.beginStopping() else { return }
        await tearDownSession()
        await startPendingPick()
    }

    /// Detaches and resets all session state before the first `await`, so nothing after a
    /// suspension touches state that a newer session could own.
    private func tearDownSession() async {
        defer { appState.finishStopping() }

        let task = captureTask
        let manager = captureManager
        let currentInterpolator = interpolator
        captureTask = nil
        captureManager = nil
        interpolator = nil
        task?.cancel()

        overlayManager?.close()
        contentPicker?.deactivate()
        lastContentWidthRatio = nil
        lastContentHeightRatio = nil
        resetRuntimeFallbacks()
        resetAutoFrameRateEstimator()

        await manager?.stopCapture()
        // Stop the interpolator's VTFrameProcessor session
        await currentInterpolator?.stop()
    }

    /// Whether `session` is still the running capture. Check after every `await` in frame
    /// processing: the capture may have been stopped or replaced meanwhile.
    private func isRunning(_ session: any CaptureManaging) -> Bool {
        !Task.isCancelled && captureManager === session && appState.isCapturing
    }

    private func processFrame(_ frame: CapturedFrame, session: any CaptureManaging) async {
        guard let overlay = overlayManager, isRunning(session), isStreamActive else { return }
        sourceFrameCount += 1
        await updateAutoFrameRateIfNeeded(for: frame, session: session)
        guard isRunning(session), isStreamActive else { return }

        let currentPTS = frame.presentationTimestamp

        // Keep content-to-buffer ratios updated so resolution or fullscreen switches mid-session
        // clip black padding cleanly instead of locking to frame 1's geometry.
        let bufferWidth = CGFloat(CVPixelBufferGetWidth(frame.pixelBuffer))
        let bufferHeight = CGFloat(CVPixelBufferGetHeight(frame.pixelBuffer))
        let contentWidth = frame.contentRect.width * frame.scaleFactor
        let contentHeight = frame.contentRect.height * frame.scaleFactor
        if bufferWidth > 0 && contentWidth > 0 && bufferHeight > 0 && contentHeight > 0 {
            let widthRatio = min(1.0, contentWidth / bufferWidth)
            let heightRatio = min(1.0, contentHeight / bufferHeight)
            let widthChanged = lastContentWidthRatio.map { abs($0 - widthRatio) > 0.002 } ?? (widthRatio < 1.0)
            let heightChanged = lastContentHeightRatio.map { abs($0 - heightRatio) > 0.002 } ?? (heightRatio < 1.0)
            if widthChanged || heightChanged {
                lastContentWidthRatio = widthRatio
                lastContentHeightRatio = heightRatio
                overlay.setContentSizeRatio(width: widthRatio, height: heightRatio)
                print("   📐 Content ratio: \(String(format: "%.3f", widthRatio))×\(String(format: "%.3f", heightRatio)) (\(Int(contentWidth))×\(Int(contentHeight))/\(Int(bufferWidth))×\(Int(bufferHeight)) px)")
            }
        }

        // If interpolation is enabled, run through interpolator
        if upscaleSettings.mode == .frameInterpolation || upscaleSettings.frameInterpolationEnabled {
            if interpolationUnsupported {
                appState.processingStatus = "Interpolation unsupported on this device"
                updateFPS(submitted: overlay.displayBufferImmediate(frame.pixelBuffer) ? 1 : 0)
                return
            }

            do {
                let spatialUpscaleEnabled = activeSpatialUpscaleEnabled ?? upscaleSettings.spatialUpscaleEnabled
                let processingResolution = activeProcessingResolution ?? upscaleSettings.processingResolution
                let activeInterpolator: RealTimeFrameInterpolation
                if let interpolator {
                    activeInterpolator = interpolator
                } else {
                    let width = Int32(CVPixelBufferGetWidth(frame.pixelBuffer))
                    let height = Int32(CVPixelBufferGetHeight(frame.pixelBuffer))
                    let dims = CMVideoDimensions(width: width, height: height)
                    let numBetween = spatialUpscaleEnabled ? 1 : max(1, min(3, upscaleSettings.interpolationMultiplier - 1))
                    let res = processingResolution.dimensions
                    let newInterpolator = try RealTimeFrameInterpolation(
                        numFrames: numBetween,
                        inputDimensions: dims,
                        maxWidth: res.width,
                        maxHeight: res.height,
                        spatialUpscale: spatialUpscaleEnabled
                    )
                    try await newInterpolator.start()
                    // Not stored yet, so a stop during the start could not have ended it.
                    guard isRunning(session) else {
                        await newInterpolator.stop()
                        return
                    }
                    interpolator = newInterpolator
                    activeInterpolator = newInterpolator
                    throughputMonitor.reset()
                }
                guard isStreamActive else { return }
                let resetHistory = needsNewPair
                needsNewPair = false
                let inputAge = ProcessInfo.processInfo.systemUptime - frame.frameRateTimestamp
                let processingStart = ContinuousClock.now
                var outputs = try await activeInterpolator.process(
                    currentBuffer: frame.pixelBuffer,
                    currentTimestamp: currentPTS,
                    resetHistory: resetHistory
                ).map(\.buffer)
                let processingTime = ContinuousClock.now - processingStart
                let isModelReady = await activeInterpolator.modelReady
                let didModelFail = await activeInterpolator.modelFailed
                guard isRunning(session), isStreamActive, !needsNewPair else { return }

                // Seeding a new pair can return the input even with a warm model.
                if isModelReady, outputs.count == 1, outputs[0] === frame.pixelBuffer {
                    updateFPS(submitted: overlay.displayBufferImmediate(frame.pixelBuffer) ? 1 : 0)
                    return
                }
                if isModelReady {
                    interpolatedFrameCount += spatialUpscaleEnabled ? max(0, outputs.count - 1) : outputs.count
                    if passthroughFrameCount > 0 {
                        if spatialUpscaleEnabled {
                            print("   ✅ Interpolation + 2x upscale active! \(outputs.count) processed frames per input")
                        } else {
                            print("   ✅ Interpolation active! \(outputs.count) interpolated + 1 original per input")
                        }
                        passthroughFrameCount = 0
                    }
                    let totalPerInput = spatialUpscaleEnabled ? outputs.count : outputs.count + 1
                    let note = throughputMonitor.isOverloaded && processingResolution.lowerResolution == nil
                        ? "At 360p limit, reduce capture FPS or multiplier"
                        : throughputStepDownNote
                    appState.processingStatus = (spatialUpscaleEnabled
                        ? "Interpolating + 2x Upscale (\(totalPerInput) frames/input)"
                        : "Interpolating (\(totalPerInput) frames/input)")
                        + (note.map { " · \($0)" } ?? "")

                    // The spatial processor already supplies the original in its output.
                    if !spatialUpscaleEnabled { outputs.append(frame.pixelBuffer) }
                    let submitted = overlay.enqueueBatch(outputs, sourcePTS: currentPTS, fps: effectiveCaptureFrameRate)
                    updateFPS(submitted: submitted)

                    await stepDownIfTooSlow(processingTime: processingTime, inputAge: inputAge,
                                            from: processingResolution, session: session)
                } else if didModelFail {
                    await advanceInterpolationFallback(session: session)
                    guard isRunning(session) else { return }
                    updateFPS(submitted: overlay.displayBufferImmediate(frame.pixelBuffer) ? 1 : 0)
                } else {
                    passthroughFrameCount += 1
                    appState.processingStatus = spatialUpscaleEnabled
                        ? "Loading model + 2x upscale (\(processingResolution.rawValue))..."
                        : "Loading model (\(processingResolution.rawValue))..."
                    updateFPS(submitted: overlay.displayBufferImmediate(frame.pixelBuffer) ? 1 : 0)
                }
                return
            } catch {
                guard isRunning(session) else { return }
                print("   Frame interpolation failed: \(error.localizedDescription)")
                await advanceInterpolationFallback(session: session)
                guard isRunning(session) else { return }
                updateFPS(submitted: overlay.displayBufferImmediate(frame.pixelBuffer) ? 1 : 0)
                return
            }
        }

        // Passthrough path
        appState.processingStatus = "Passthrough (\(upscaleSettings.mode.rawValue))"
        updateFPS(submitted: overlay.displayBufferImmediate(frame.pixelBuffer) ? 1 : 0)
    }

    private func updateFPS(submitted: Int) {
        frameCount += submitted
        let now = Date()
        let elapsed = now.timeIntervalSince(lastFPSTime)

        if elapsed >= 1.0 {
            let fps = Double(frameCount) / elapsed
            currentSourceFPS = Double(sourceFrameCount) / elapsed
            appState.updateFPS(fps)
            frameCount = 0
            sourceFrameCount = 0
            lastFPSTime = now

            var processingRes: CGSize? = nil
            if let interp = interpolator {
                let outDims = interp.outputDimensions
                processingRes = CGSize(width: CGFloat(outDims.width), height: CGFloat(outDims.height))
            }
            overlayManager?.updateDebugInfo(
                fps: fps,
                sourceFPS: currentSourceFPS,
                captureDrops: captureManager?.captureDropCount ?? 0,
                effectiveCaptureFPS: effectiveCaptureFrameRate,
                autoCaptureFPS: captureSettings.autoFrameRateEnabled,
                estimatedGameFPS: frameRateEstimator.estimatedFrameRate,
                status: appState.processingStatus,
                captureRes: captureSettings.captureResolution,
                processingRes: processingRes,
                mode: upscaleSettings.mode.rawValue
            )
        }
    }

    private func matchCaptureResolutionToWindow() async {
        // No-op: window ID may map to auxiliary windows with tiny dimensions.
        // Default 1920x1080 is reliable. The minor content padding (~3%) is acceptable.
    }

    /// Resolves the window ID to overlay from a picked filter's style and included windows.
    /// Returns `nil` for display captures (or when no window is present) so they use a standalone window.
    nonisolated static func overlayWindowID(
        style: SCShareableContentStyle,
        windows: [(windowID: CGWindowID, area: CGFloat)]
    ) -> CGWindowID? {
        switch style {
        case .window, .application:
            return windows.max(by: { $0.area < $1.area })?.windowID
        case .display, .none:
            return nil
        @unknown default:
            return nil
        }
    }

    static func overlayWindowID(for filter: SCContentFilter) -> CGWindowID? {
        let windows = filter.includedWindows.map { window in
            (windowID: window.windowID, area: window.frame.width * window.frame.height)
        }
        return overlayWindowID(style: filter.style, windows: windows)
    }

    /// Creates the appropriate display: floating click-through overlay on the target window,
    /// or standalone window for display captures / unresolvable windows.
    private func createDisplayForCapture(overlay: OverlayManager, filter: SCContentFilter?) {
        let targetWindowID: CGWindowID?
        if let filter {
            targetWindowID = Self.overlayWindowID(for: filter)
        } else {
            targetWindowID = captureSettings.targetWindowID
        }

        if let windowID = targetWindowID, overlay.createOverlayOnWindow(windowID: windowID) {
            overlay.show()
            print("   🎯 Overlay mode: tracking window \(windowID)")
        } else {
            let captureSize = captureSettings.captureResolution
            overlay.createDisplayWindow(contentSize: captureSize)
            overlay.show()
            print("   🖥️ Standalone window mode")
        }
    }

    private func advanceInterpolationFallback(session: any CaptureManaging) async {
        let current = InterpolationFallback(
            resolution: activeProcessingResolution ?? upscaleSettings.processingResolution,
            spatialUpscaleEnabled: activeSpatialUpscaleEnabled ?? upscaleSettings.spatialUpscaleEnabled
        )
        let recommended = DeviceCapabilityDatabase.shared.recommendedFrameInterpolationResolution() ?? .p720
        let requested = upscaleSettings.processingResolution
        let plainResolution = requested.dimensions.width < recommended.dimensions.width ? requested : recommended
        let next = current.next(plainResolution: plainResolution)
        await discardInterpolator()
        guard isRunning(session) else { return }
        if let next {
            activeProcessingResolution = next.resolution
            activeSpatialUpscaleEnabled = next.spatialUpscaleEnabled
            passthroughFrameCount = 0
            appState.processingStatus = current.spatialUpscaleEnabled && !next.spatialUpscaleEnabled
                ? "2x upscale unsupported, using plain interpolation"
                : "Trying interpolation at \(next.resolution.rawValue)"
        } else {
            interpolationUnsupported = true
            appState.processingStatus = "Interpolation unsupported on this device"
        }
    }

    /// Lowers the processing resolution for this session when interpolation cannot keep up with
    /// the capture rate. The resolution chosen in Preferences is left untouched.
    private func stepDownIfTooSlow(
        processingTime: Duration,
        inputAge: Double,
        from current: ProcessingResolution,
        session: any CaptureManaging
    ) async {
        guard upscaleSettings.autoStepDownEnabled else { return }

        // In auto capture mode the stream samples at a high ceiling, so judge against the detected
        // game rate once there is one.
        let targetFrameRate: Int
        if captureSettings.autoFrameRateEnabled {
            guard let estimated = frameRateEstimator.estimatedFrameRate else { return }
            targetFrameRate = estimated
        } else {
            targetFrameRate = effectiveCaptureFrameRate
        }

        let seconds = Double(processingTime.components.seconds) + Double(processingTime.components.attoseconds) / 1e18
        guard let median = throughputMonitor.observe(
            processingTime: seconds,
            frameInterval: 1.0 / Double(max(1, targetFrameRate)),
            inputAge: inputAge
        ), let lower = current.lowerResolution else { return }

        await discardInterpolator()
        guard isRunning(session) else { return }

        activeProcessingResolution = lower
        passthroughFrameCount = 0
        throughputStepDownNote = "\(current.rawValue) too slow, using \(lower.rawValue)"
        print(String(
            format: "   🔽 %@ falling behind (median %.0f ms at %d FPS), stepping down to %@",
            current.rawValue, median * 1000, targetFrameRate, lower.rawValue
        ))
    }

    /// Detaches the interpolator before awaiting its teardown, so the `await` cannot clear a newer one.
    private func discardInterpolator() async {
        overlayManager?.resetPresentation()
        throughputMonitor.reset()
        let current = interpolator
        interpolator = nil
        await current?.stop()
    }

    private func resetRuntimeFallbacks() {
        throughputMonitor.reset()
        throughputStepDownNote = nil
        activeProcessingResolution = nil
        activeSpatialUpscaleEnabled = nil
        interpolationUnsupported = false
    }

    func setDebugOverlay(_ visible: Bool) {
        settingsStore.showDebugHUD = visible
        overlayManager?.showDebugOverlay = visible
    }

    func updateUpscaleSettings(_ newSettings: UpscaleSettings) {
        upscaleSettings = newSettings
        resetRuntimeFallbacks()
        videoToolboxUpscaler?.updateSettings(newSettings)
    }

    func updateCaptureSettings(_ newSettings: CaptureSettings) {
        let autoFrameRateChanged = captureSettings.autoFrameRateEnabled != newSettings.autoFrameRateEnabled
        captureSettings = newSettings

        if autoFrameRateChanged {
            resetAutoFrameRateEstimator()
        }
    }

    // MARK: - Picker

    func presentPicker() {
        guard PermissionManager.shared.isScreenRecordingAvailable else {
            reportError(PermissionManager.screenRecordingUnavailableMessage)
            return
        }
        ensureContentPicker()
        contentPicker?.present()
    }

    private func ensureContentPicker() {
        guard contentPicker == nil else { return }
        let picker = ContentPickerController()
        picker.onFilterSelected = { [weak self] filter in
            Task { @MainActor in
                await self?.handlePickedFilter(filter)
            }
        }
        picker.onStartFailed = { [weak self] message in
            self?.reportError("Content picker failed: \(message)")
        }
        contentPicker = picker
    }

    /// Starts capturing newly picked content, replacing any current capture. A full restart is needed
    /// even mid-capture: picked content uses the standalone window and has its own padding ratio.
    func handlePickedFilter(_ filter: SCContentFilter) async {
        pickedFilter = filter
        if appState.isStarting || appState.isStopping {
            pendingPickedFilter = filter
        } else if appState.isCapturing {
            pendingPickedFilter = filter
            await stopCapture()  // Starts the pending pick once teardown finishes.
        } else {
            await beginCapture(filter: filter)
        }
    }

    private var activeCaptureSettings: CaptureSettings {
        var settings = captureSettings
        settings.frameRate = effectiveCaptureFrameRate
        return settings
    }

    private func prepareCaptureFrameRateForStart() {
        effectiveCaptureFrameRate = captureSettings.initialCaptureFrameRate
        resetAutoFrameRateEstimator()
        videoToolboxUpscaler?.updateSourceFrameRate(effectiveCaptureFrameRate)
    }

    private func resetAutoFrameRateEstimator() {
        frameRateEstimator.reset(initialFrameRate: effectiveCaptureFrameRate)
    }

    private func updateAutoFrameRateIfNeeded(for frame: CapturedFrame, session: any CaptureManaging) async {
        guard captureSettings.autoFrameRateEnabled else { return }

        guard let recommendedFrameRate = frameRateEstimator.observe(
            timestamp: frame.frameRateTimestamp,
            changedAreaRatio: frame.changedAreaRatio
        ) else {
            return
        }

        guard recommendedFrameRate != effectiveCaptureFrameRate else { return }

        do {
            try await session.updateFrameRate(recommendedFrameRate)
            guard isRunning(session) else { return }
            throughputMonitor.reset()
            effectiveCaptureFrameRate = recommendedFrameRate
            videoToolboxUpscaler?.updateSourceFrameRate(recommendedFrameRate)
            appState.processingStatus = "Auto capture FPS: \(recommendedFrameRate)"
            print("   🎚️ Auto capture FPS adjusted to \(recommendedFrameRate)")
        } catch {
            guard isRunning(session) else { return }
            resetAutoFrameRateEstimator()
            appState.processingStatus = "Auto capture FPS update failed"
            print("   ⚠️ Auto capture FPS update failed: \(error.localizedDescription)")
        }
    }
}
