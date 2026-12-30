//
//  CaptureSession.swift
//  MetalDuck
//
//  Created by Roberto Camargo on 07/11/25.
//

import Foundation
import ScreenCaptureKit
import CoreVideo
import CoreMedia

class CaptureSession {
    private var stream: SCStream?
    private var streamConfig: SCStreamConfiguration?
    private var streamOutput: StreamOutput?
    private var streamDelegate: CaptureStreamDelegate?
    private let settings: CaptureSettings

    private var handoff: CaptureFrameHandoff<CapturedFrame>?

    init(settings: CaptureSettings) {
        self.settings = settings
    }

    /// Captured frames discarded because the capture loop was behind.
    var captureDropCount: Int {
        handoff?.dropCount ?? 0
    }

    /// `onActivityChange` is called on a ScreenCaptureKit queue when the captured content goes
    /// away (false) or comes back (true).
    func startCapture(
        filter: SCContentFilter? = nil,
        onActivityChange: @escaping @Sendable (Bool) -> Void = { _ in }
    ) async throws -> AsyncThrowingStream<CapturedFrame, Error> {
        let pickedOrConfigured: SCContentFilter?
        if let filter {
            pickedOrConfigured = filter
        } else {
            pickedOrConfigured = await settings.contentFilter()
        }
        guard let contentFilter = pickedOrConfigured else {
            throw CaptureError.invalidContentFilter
        }

        let streamConfig: SCStreamConfiguration
        if let preset = settings.selectedDynamicRangePreset?.scDynamicRangePreset {
            streamConfig = SCStreamConfiguration(preset: preset)
        } else {
            streamConfig = SCStreamConfiguration()
        }

        streamConfig.width = Int(settings.captureResolution.width)
        streamConfig.height = Int(settings.captureResolution.height)
        streamConfig.minimumFrameInterval = CaptureSettings.frameInterval(for: settings.frameRate)
        streamConfig.queueDepth = 5
        streamConfig.showsCursor = false
        streamConfig.capturesAudio = false
        self.streamConfig = streamConfig

        let (frameStream, handoff) = CaptureFrameHandoff<CapturedFrame>.make()
        self.handoff = handoff

        let delegate = CaptureStreamDelegate(continuation: handoff.continuation, onActivityChange: onActivityChange)
        streamDelegate = delegate
        streamOutput = StreamOutput(handoff: handoff)

        stream = SCStream(filter: contentFilter, configuration: streamConfig, delegate: delegate)

        try stream?.addStreamOutput(
            streamOutput!,
            type: .screen,
            sampleHandlerQueue: DispatchQueue(label: "com.metalduck.capture", qos: .userInitiated)
        )

        try await stream?.startCapture()

        return frameStream
    }

    func updateFrameRate(_ frameRate: Int) async throws {
        guard let stream, let streamConfig else { return }

        streamConfig.minimumFrameInterval = CaptureSettings.frameInterval(for: frameRate)
        try await stream.updateConfiguration(streamConfig)
    }

    func updateContentFilter(_ filter: SCContentFilter) async {
        do {
            try await stream?.updateContentFilter(filter)
        } catch {
            print("Error updating content filter: \(error.localizedDescription)")
        }
    }

    func stop() async {
        let alreadyStopped = streamDelegate?.didStopExternally ?? false
        let shouldStopStream: Bool
        if alreadyStopped {
            shouldStopStream = false
        } else if #available(macOS 27.0, *), let stream {
            shouldStopStream = stream.isCapturing
        } else {
            shouldStopStream = stream != nil
        }

        if shouldStopStream {
            do {
                try await stream?.stopCapture()
            } catch {
                print("Error stopping capture: \(error.localizedDescription)")
            }
        }
        handoff?.continuation.finish()
        handoff = nil
        stream = nil
        streamConfig = nil
        streamOutput = nil
        streamDelegate = nil
    }

    enum CaptureError: LocalizedError {
        case invalidContentFilter
        case streamCreationFailed

        var errorDescription: String? {
            switch self {
            case .invalidContentFilter:
                return "The selected window or display is no longer available."
            case .streamCreationFailed:
                return "Failed to create capture stream."
            }
        }
    }
}

private class StreamOutput: NSObject, SCStreamOutput {
    private let handoff: CaptureFrameHandoff<CapturedFrame>

    init(handoff: CaptureFrameHandoff<CapturedFrame>) {
        self.handoff = handoff
    }

    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        guard let frame = CapturedFrame.from(sampleBuffer: sampleBuffer) else { return }
        handoff.yield(frame)
    }
}
