//
//  AppStateTests.swift
//  MetalDuckTests
//
//  Tests the capture lifecycle state without starting ScreenCaptureKit.
//

import Testing
@testable import MetalDuck

@MainActor
struct AppStateTests {

    @Test("Only the first of two overlapping start requests is accepted", .tags(.capture))
    func overlappingStartsCollapse() {
        let state = AppState()

        #expect(state.beginStarting())
        #expect(!state.beginStarting(), "A second start must be refused while the first is in flight.")
        #expect(state.isStarting)
        #expect(!state.isCapturing)
    }

    @Test("A start request is refused while capturing", .tags(.capture))
    func startIsRefusedWhileCapturing() {
        let state = AppState()
        #expect(state.beginStarting())
        state.startCapture()

        #expect(state.isCapturing)
        #expect(!state.isStarting)
        #expect(!state.beginStarting())
    }

    @Test("A failed start can be retried", .tags(.capture))
    func failedStartCanBeRetried() {
        let state = AppState()
        #expect(state.beginStarting())
        state.cancelStarting()

        #expect(!state.isStarting)
        #expect(state.beginStarting())
    }

    @Test("Capture can be started again after stopping", .tags(.capture))
    func startAfterStop() {
        let state = AppState()
        #expect(state.beginStarting())
        state.startCapture()
        state.stopCapture()

        #expect(!state.isCapturing)
        #expect(state.beginStarting())
    }

    // MARK: - Stopping

    @Test("A start is refused until the previous capture is fully torn down", .tags(.capture))
    func stoppingBlocksStarting() {
        let state = AppState()
        #expect(state.beginStarting())
        state.startCapture()

        #expect(state.beginStopping())
        #expect(state.isStopping)
        #expect(!state.beginStarting(), "The old session is still being torn down.")

        state.finishStopping()
        #expect(!state.isStopping)
        #expect(state.beginStarting())
    }

    @Test("A stop is refused when idle or already stopping", .tags(.capture))
    func redundantStopsAreRefused() {
        let state = AppState()
        #expect(!state.beginStopping(), "Nothing to stop.")
        #expect(!state.isStopping)

        #expect(state.beginStarting())
        state.startCapture()
        #expect(state.beginStopping())
        #expect(!state.beginStopping(), "A second stop must be refused while the first is in flight.")
    }

    @Test("Beginning a stop clears the running flags right away", .tags(.capture))
    func beginStoppingClearsRunningFlags() {
        let state = AppState()
        #expect(state.beginStarting())
        state.startCapture()
        state.isUpscaling = true

        #expect(state.beginStopping())
        #expect(!state.isCapturing)
        #expect(!state.isUpscaling)
        #expect(!state.isOverlayVisible)
    }
}
