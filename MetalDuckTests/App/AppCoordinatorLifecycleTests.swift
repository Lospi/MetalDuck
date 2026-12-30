//
//  AppCoordinatorLifecycleTests.swift
//  MetalDuckTests
//
//  Tests the coordinator's session handling with a fake capture manager and overlay, so no
//  ScreenCaptureKit stream, window or saved setting is touched.
//

import CoreMedia
import CoreVideo
import Foundation
import IOSurface
import ScreenCaptureKit
import Testing
@testable import MetalDuck

@MainActor
struct AppCoordinatorLifecycleTests {

    // MARK: - Slow stops

    @Test("A slow stop refuses new starts and cannot tear down the next session", .tags(.capture))
    func slowStopBlocksOverlappingStart() async throws {
        let harness = try Harness()
        defer { harness.cleanUp() }
        let coordinator = harness.coordinator

        await coordinator.beginCapture(filter: nil)
        let first = try #require(harness.managers.first)
        #expect(coordinator.appState.isCapturing)

        first.stopGate.close()
        let stop = Task { await coordinator.stopCapture() }
        try await waitUntil { first.stopGate.isWaiting }

        #expect(coordinator.appState.isStopping)
        await coordinator.beginCapture(filter: nil)
        await coordinator.startCapture()
        #expect(harness.managers.count == 1, "No session may start while the old one is being torn down.")
        #expect(!coordinator.appState.isStarting)

        first.stopGate.open()
        await stop.value
        #expect(!coordinator.appState.isStopping)

        await coordinator.beginCapture(filter: nil)
        #expect(harness.managers.count == 2)
        #expect(coordinator.appState.isCapturing)
        #expect(harness.managers[1].stopCount == 0)
        #expect(harness.errors.isEmpty)
    }

    @Test("Closing the standalone window stops the capture", .tags(.capture))
    func closingWindowStopsCapture() async throws {
        let harness = try Harness()
        defer { harness.cleanUp() }

        await harness.coordinator.beginCapture(filter: nil)
        harness.overlay.onDisplayWindowClosed?()

        try await waitUntil { harness.managers.first?.stopCount == 1 }
        #expect(!harness.coordinator.appState.isCapturing)
    }

    // MARK: - Stale frames

    @Test("A frame suspended in a frame rate update leaves nothing behind for the next session", .tags(.capture))
    func stopDuringFrameRateUpdate() async throws {
        let harness = try Harness()
        defer { harness.cleanUp() }
        let coordinator = harness.coordinator
        coordinator.captureSettings.autoFrameRateEnabled = true

        await coordinator.beginCapture(filter: nil)
        let first = try #require(harness.managers.first)
        first.updateGate.close()

        // A steady 60 FPS source makes the estimator ask for 60 instead of the 120 FPS ceiling.
        for index in 0..<300 {
            first.send(try makeFrame(seconds: Double(index) / 60, contentWidth: 48))
        }
        try await waitUntil { first.updateGate.isWaiting }
        #expect(harness.overlay.contentWidthRatios == [0.75])

        await coordinator.stopCapture()
        // A frame that wrongly carries on after the update would now create an interpolator.
        coordinator.upscaleSettings.mode = .frameInterpolation
        first.updateGate.open()
        try await waitUntil { first.finishedUpdates == 1 }
        try await Task.sleep(for: .milliseconds(100))

        #expect(harness.overlay.contentWidthRatios == [0.75], "The stale frame must not touch the overlay.")
        #expect(coordinator.interpolator == nil)

        coordinator.upscaleSettings.mode = .temporal
        coordinator.captureSettings.autoFrameRateEnabled = false
        await coordinator.beginCapture(filter: nil)
        try #require(harness.managers.count == 2)
        harness.managers[1].send(try makeFrame(seconds: 100, contentWidth: 32))
        try await waitUntil { harness.overlay.contentWidthRatios.count == 2 }
        #expect(harness.overlay.contentWidthRatios == [0.75, 0.5], "The new session applies its own ratio.")
    }

    // MARK: - Re-picking content

    @Test("Picking content mid-capture restarts into the standalone window", .tags(.capture))
    func pickMidCaptureRestarts() async throws {
        let harness = try Harness()
        defer { harness.cleanUp() }
        let coordinator = harness.coordinator
        coordinator.captureSettings.targetWindowID = 42

        await coordinator.beginCapture(filter: nil)
        #expect(harness.overlay.displays == [.overlay(42)])

        let picked = SCContentFilter()
        await coordinator.handlePickedFilter(picked)

        try #require(harness.managers.count == 2)
        #expect(harness.managers[0].stopCount == 1)
        #expect(harness.managers[1].filter === picked)
        #expect(harness.overlay.displays == [.overlay(42), .standalone])
        #expect(coordinator.appState.isCapturing)
    }

    @Test("Only the newest pick made while starting is captured", .tags(.capture))
    func pickWhileStartingIsQueued() async throws {
        let harness = try Harness()
        defer { harness.cleanUp() }
        let coordinator = harness.coordinator
        harness.configure = { index, manager in
            if index == 0 { manager.startGate.close() }
        }

        let start = Task { await coordinator.beginCapture(filter: nil) }
        try await waitUntil { harness.managers.first?.startGate.isWaiting == true }

        let newest = SCContentFilter()
        await coordinator.handlePickedFilter(SCContentFilter())
        await coordinator.handlePickedFilter(newest)
        #expect(harness.managers.count == 1)

        harness.managers[0].startGate.open()
        await start.value

        try #require(harness.managers.count == 2)
        #expect(harness.managers[0].stopCount == 1)
        #expect(harness.managers[1].filter === newest)
        #expect(coordinator.appState.isCapturing)
    }

    @Test("A pick made while the failing start was in flight still starts", .tags(.capture))
    func pickSurvivesFailedStart() async throws {
        let harness = try Harness()
        defer { harness.cleanUp() }
        let coordinator = harness.coordinator
        harness.configure = { index, manager in
            guard index == 0 else { return }
            manager.startGate.close()
            manager.startError = FakeError.failed
        }

        let start = Task { await coordinator.beginCapture(filter: SCContentFilter()) }
        try await waitUntil { harness.managers.first?.startGate.isWaiting == true }
        let picked = SCContentFilter()
        await coordinator.handlePickedFilter(picked)
        harness.managers[0].startGate.open()
        await start.value

        try #require(harness.managers.count == 2)
        #expect(harness.managers[1].filter === picked)
        #expect(coordinator.appState.isCapturing)
        #expect(coordinator.appState.captureError == nil)
    }

    @Test("A pick made while stopping starts once teardown finishes", .tags(.capture))
    func pickWhileStoppingIsQueued() async throws {
        let harness = try Harness()
        defer { harness.cleanUp() }
        let coordinator = harness.coordinator

        await coordinator.beginCapture(filter: nil)
        let first = try #require(harness.managers.first)
        first.stopGate.close()
        let stop = Task { await coordinator.stopCapture() }
        try await waitUntil { first.stopGate.isWaiting }

        let picked = SCContentFilter()
        await coordinator.handlePickedFilter(picked)
        #expect(harness.managers.count == 1)

        first.stopGate.open()
        await stop.value
        try #require(harness.managers.count == 2)
        #expect(harness.managers[1].filter === picked)
        #expect(coordinator.appState.isCapturing)
    }

    // MARK: - Stream activity

    @Test("Stream activity hides and restores the overlay, but only for the current session", .tags(.capture))
    func streamActivityUpdatesOverlay() async throws {
        let harness = try Harness()
        defer { harness.cleanUp() }
        let coordinator = harness.coordinator
        let state = coordinator.appState

        await coordinator.beginCapture(filter: nil)
        let first = try #require(harness.managers.first)
        #expect(state.isOverlayVisible)

        first.onActivityChange?(false)
        try await waitUntil { !state.isOverlayVisible }
        #expect(state.processingStatus == "Target window inactive")

        first.onActivityChange?(true)
        try await waitUntil { state.isOverlayVisible }
        #expect(state.processingStatus == "Capturing")
        #expect(harness.overlay.activityChanges == [false, true])

        await coordinator.stopCapture()
        await coordinator.beginCapture(filter: nil)
        first.onActivityChange?(false)
        try await Task.sleep(for: .milliseconds(50))
        #expect(state.isOverlayVisible, "A stale session must not hide the new overlay.")
        #expect(harness.overlay.activityChanges == [false, true])
    }

    // MARK: - Errors

    @Test("A failed start is shown to the user and can be retried", .tags(.capture))
    func failedStartIsReported() async throws {
        let harness = try Harness()
        defer { harness.cleanUp() }
        harness.configure = { index, manager in
            if index == 0 { manager.startError = FakeError.failed }
        }

        await harness.coordinator.beginCapture(filter: nil)

        let message = "Failed to start capture: Fake failure"
        #expect(harness.errors == [message])
        #expect(harness.coordinator.appState.captureError == message)
        #expect(!harness.coordinator.appState.isStarting)

        await harness.coordinator.beginCapture(filter: nil)
        #expect(harness.coordinator.appState.isCapturing)
        #expect(harness.coordinator.appState.captureError == nil)
    }

    @Test("A stream error is shown to the user and stops the capture", .tags(.capture))
    func streamErrorIsReported() async throws {
        let harness = try Harness()
        defer { harness.cleanUp() }

        await harness.coordinator.beginCapture(filter: nil)
        let manager = try #require(harness.managers.first)
        manager.fail(FakeError.failed)
        try await waitUntil { manager.stopCount == 1 }

        let message = "Capture stream error: Fake failure"
        #expect(harness.errors == [message])
        #expect(harness.coordinator.appState.captureError == message)
        #expect(!harness.coordinator.appState.isCapturing)
    }

    // MARK: - Settings

    @Test("Changed settings are saved to the injected store", .tags(.settings))
    func settingsArePersisted() throws {
        let harness = try Harness()
        defer { harness.cleanUp() }

        harness.coordinator.captureSettings.frameRate = 90
        harness.coordinator.upscaleSettings.processingResolution = .p360
        harness.coordinator.setDebugOverlay(false)

        #expect(harness.store.loadCaptureSettings().frameRate == 90)
        #expect(harness.store.loadUpscaleSettings().processingResolution == .p360)
        #expect(!harness.store.showDebugHUD)
        #expect(!harness.overlay.showDebugOverlay)
    }

    // MARK: - Picked filter overlay target resolution

    @Test("Picked window and application filters resolve to the largest included window", .tags(.capture))
    func pickedWindowFilterResolvesLargestWindow() {
        let auxiliary: (windowID: CGWindowID, area: CGFloat) = (2812, 66 * 20)
        let mainWindow: (windowID: CGWindowID, area: CGFloat) = (2687, 1800 * 1030)

        #expect(AppCoordinator.overlayWindowID(style: .window, windows: [auxiliary, mainWindow]) == 2687)
        #expect(AppCoordinator.overlayWindowID(style: .application, windows: [auxiliary, mainWindow]) == 2687)
        #expect(AppCoordinator.overlayWindowID(style: .window, windows: []) == nil)
    }

    @Test("Picked display filters use standalone window mode instead of overlaying a window", .tags(.capture))
    func pickedDisplayFilterUsesStandaloneWindow() {
        let window: (windowID: CGWindowID, area: CGFloat) = (2687, 1800 * 1030)

        #expect(AppCoordinator.overlayWindowID(style: .display, windows: [window]) == nil)
        #expect(AppCoordinator.overlayWindowID(style: .none, windows: [window]) == nil)
    }

    @Test("Content ratio updates mid-session when the game changes resolution or aspect ratio", .tags(.capture))
    func contentRatioUpdatesMidSession() async throws {
        let harness = try Harness()
        defer { harness.cleanUp() }
        harness.coordinator.upscaleSettings.mode = .temporal

        await harness.coordinator.beginCapture(filter: nil)
        let manager = try #require(harness.managers.first)

        manager.send(try makeFrame(seconds: 1, contentWidth: 48))
        try await waitUntil { harness.overlay.contentWidthRatios == [0.75] }

        // Simulate a level/resolution change narrowing content width inside the same capture buffer.
        manager.send(try makeFrame(seconds: 2, contentWidth: 32))
        try await waitUntil { harness.overlay.contentWidthRatios == [0.75, 0.5] }
    }

    // MARK: - Helpers

    private func waitUntil(
        _ condition: () -> Bool,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            try #require(ContinuousClock.now < deadline, "Timed out waiting.", sourceLocation: sourceLocation)
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    /// A frame in a 64 pixel wide buffer whose content covers `contentWidth` pixels.
    private func makeFrame(seconds: Double, contentWidth: CGFloat) throws -> CapturedFrame {
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32BGRA, attributes, &buffer)
        let pixelBuffer = try #require(buffer)
        let surface = try #require(CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue())
        return CapturedFrame(
            surface: unsafeBitCast(surface, to: IOSurface.self),
            pixelBuffer: pixelBuffer,
            presentationTimestamp: CMTime(seconds: seconds, preferredTimescale: 600),
            frameRateTimestamp: seconds,
            changedAreaRatio: 1,
            contentRect: CGRect(x: 0, y: 0, width: contentWidth, height: 64),
            contentScale: 1,
            scaleFactor: 1
        )
    }
}

// MARK: - Fakes

private enum FakeError: LocalizedError {
    case failed
    var errorDescription: String? { "Fake failure" }
}

/// Holds callers of `pass()` while closed.
@MainActor
private final class Gate {
    private var isOpen = true
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var isWaiting: Bool { !waiters.isEmpty }

    func close() { isOpen = false }

    func open() {
        isOpen = true
        let resumed = waiters
        waiters = []
        resumed.forEach { $0.resume() }
    }

    func pass() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

@MainActor
private final class FakeCaptureManager: CaptureManaging {
    let startGate = Gate()
    let stopGate = Gate()
    let updateGate = Gate()
    var startError: Error?

    private(set) var filter: SCContentFilter?
    private(set) var onActivityChange: (@Sendable (Bool) -> Void)?
    private(set) var stopCount = 0
    private(set) var finishedUpdates = 0
    private var continuation: AsyncThrowingStream<CapturedFrame, Error>.Continuation?

    func startCapture(
        filter: SCContentFilter?,
        onActivityChange: @escaping @Sendable (Bool) -> Void
    ) async throws -> AsyncThrowingStream<CapturedFrame, Error> {
        self.filter = filter
        self.onActivityChange = onActivityChange
        await startGate.pass()
        if let startError { throw startError }
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: CapturedFrame.self)
        self.continuation = continuation
        return stream
    }

    func stopCapture() async {
        stopCount += 1
        await stopGate.pass()
        continuation?.finish()
    }

    func updateFrameRate(_ frameRate: Int) async throws {
        await updateGate.pass()
        finishedUpdates += 1
    }

    func updateContentFilter(_ filter: SCContentFilter) async {}

    func send(_ frame: CapturedFrame) { continuation?.yield(frame) }
    func fail(_ error: Error) { continuation?.finish(throwing: error) }
}

/// Records what the coordinator asks for without creating windows.
@MainActor
private final class SpyOverlayManager: OverlayManager {
    enum Display: Equatable {
        case overlay(CGWindowID)
        case standalone
    }

    private(set) var displays: [Display] = []
    private(set) var contentWidthRatios: [CGFloat] = []
    private(set) var activityChanges: [Bool] = []

    @discardableResult
    override func createOverlayOnWindow(windowID: CGWindowID) -> Bool {
        displays.append(.overlay(windowID))
        return true
    }
    override func createDisplayWindow(contentSize: CGSize) { displays.append(.standalone) }
    override func setContentWidthRatio(_ ratio: CGFloat) { contentWidthRatios.append(ratio) }
    override func setContentActive(_ isActive: Bool) { activityChanges.append(isActive) }
}

/// A coordinator wired to fakes and a throwaway settings suite.
@MainActor
private final class Harness {
    let store: SettingsStore
    let overlay = SpyOverlayManager()
    /// Prepares each fake manager as it is created, given its index.
    var configure: (Int, FakeCaptureManager) -> Void = { _, _ in }
    private(set) var managers: [FakeCaptureManager] = []
    private(set) var errors: [String] = []
    private(set) lazy var coordinator = AppCoordinator(
        settingsStore: store,
        overlayManager: overlay,
        captureManagerFactory: { [unowned self] _ in
            let manager = FakeCaptureManager()
            configure(managers.count, manager)
            managers.append(manager)
            return manager
        },
        errorPresenter: { [unowned self] in errors.append($0) }
    )

    private let suiteName = "MetalDuckTests.\(UUID().uuidString)"
    private let defaults: UserDefaults

    init() throws {
        defaults = try #require(UserDefaults(suiteName: suiteName))
        store = SettingsStore(defaults: defaults)
    }

    func cleanUp() {
        defaults.removePersistentDomain(forName: suiteName)
    }
}
