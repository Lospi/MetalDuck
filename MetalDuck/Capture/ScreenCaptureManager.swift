//
//  ScreenCaptureManager.swift
//  MetalDuck
//
//  Created by Roberto Camargo on 07/11/25.
//

import AppKit
import CoreMedia
import Foundation
import ScreenCaptureKit

/// One capture's stream lifecycle, as `AppCoordinator` uses it.
protocol CaptureManaging: AnyObject, Sendable {
    /// Captured frames discarded in the current session because the capture loop was behind.
    /// Zero when no session is active.
    var captureDropCount: Int { get }
    func startCapture(
        filter: SCContentFilter?,
        onActivityChange: @escaping @Sendable (Bool) -> Void
    ) async throws -> AsyncThrowingStream<CapturedFrame, Error>
    func stopCapture() async
    func updateFrameRate(_ frameRate: Int) async throws
    func updateContentFilter(_ filter: SCContentFilter) async
}

extension CaptureManaging {
    var captureDropCount: Int { 0 }
}

class ScreenCaptureManager: CaptureManaging {
    private var captureSession: CaptureSession?
    private let settings: CaptureSettings

    init(settings: CaptureSettings) {
        self.settings = settings
    }

    /// Starts capturing `filter`, or the target from the settings when no filter is given.
    func startCapture(
        filter: SCContentFilter? = nil,
        onActivityChange: @escaping @Sendable (Bool) -> Void = { _ in }
    ) async throws -> AsyncThrowingStream<CapturedFrame, Error> {
        guard PermissionManager.shared.isScreenRecordingAvailable else {
            throw CaptureError.screenRecordingUnavailable
        }

        if !PermissionManager.shared.hasScreenRecordingPermission {
            let granted = await PermissionManager.shared.requestScreenRecordingPermission()
            guard granted else {
                throw CaptureError.permissionDenied
            }
        }

        captureSession = CaptureSession(settings: settings)
        return try await captureSession!.startCapture(filter: filter, onActivityChange: onActivityChange)
    }

    var isCapturing: Bool {
        captureSession != nil
    }

    var captureDropCount: Int {
        captureSession?.captureDropCount ?? 0
    }

    func stopCapture() async {
        await captureSession?.stop()
        captureSession = nil
    }

    func updateFrameRate(_ frameRate: Int) async throws {
        try await captureSession?.updateFrameRate(frameRate)
    }

    /// Switches a running capture to different content.
    func updateContentFilter(_ filter: SCContentFilter) async {
        await captureSession?.updateContentFilter(filter)
    }

    static func getAvailableWindows() async -> [SCWindow] {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else {
            return []
        }
        return content.windows
    }

    static func getAvailableDisplays() async -> [SCDisplay] {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else {
            return []
        }
        return content.displays
    }

    enum CaptureError: LocalizedError {
        case screenRecordingUnavailable
        case permissionDenied
        case sessionNotStarted

        var errorDescription: String? {
            switch self {
            case .screenRecordingUnavailable:
                return PermissionManager.screenRecordingUnavailableMessage
            case .permissionDenied:
                return "Screen recording permission is required."
            case .sessionNotStarted:
                return "Capture session is not started."
            }
        }
    }
}
