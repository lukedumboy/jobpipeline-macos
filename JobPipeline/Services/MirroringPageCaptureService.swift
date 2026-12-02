import Foundation

/// Coordinates the existing scrolling capture and long-image stitching services
/// for callers that do not own a SwiftUI view. The singleton is intentional:
/// iPhone Mirroring accepts only one scroll-driving workflow at a time.
@MainActor
final class MirroringPageCaptureService {
    static let shared = MirroringPageCaptureService()

    struct Result {
        let sequence: MirroringScrollService.SequenceResult
        /// A reliable complete image, or a reliable prefix when quality reports
        /// `.partial`. It is nil only when no safe long image could be formed.
        let stitchedImage: MirroringImageStitchingService.Result?
        let stitchingError: String?
    }

    enum CaptureError: LocalizedError {
        case captureInProgress
        case windowUnavailable(MirroringWindowService.State)

        var errorDescription: String? {
            switch self {
            case .captureInProgress:
                "iPhone Mirroring 正在进行另一项页面采集，请等待其完成。"
            case let .windowUnavailable(state):
                switch state {
                case .screenRecordingPermissionRequired:
                    "JobPipeline 尚未获得屏幕录制权限。"
                case .mirroringNotRunning:
                    "iPhone Mirroring 未启动。"
                case .mirroringNotConnected:
                    "未检测到可用的 iPhone Mirroring 窗口。"
                case let .windowUnavailable(_, reason):
                    "镜像窗口当前不可捕获：\(reason)"
                case .windowAvailable:
                    "无法使用当前 iPhone Mirroring 窗口。"
                }
            }
        }
    }

    private let windowService = MirroringWindowService()
    private let captureService = MirroringCaptureService()
    private let scrollService = MirroringScrollService()
    private let stitchingService = MirroringImageStitchingService()
    private(set) var isCapturing = false

    private init() {}

    /// Captures from the user's current page position. The existing scroll
    /// service owns pointer restoration, foreground-app restoration, bottom
    /// detection, and its internal frame/output safety limits.
    func captureCurrentPage(
        entryPoint: String = "ui",
        requestID: String? = nil,
        timing: MirroringScrollService.Timing = .standard,
        maximumDuration: Duration? = nil,
        onFrameCaptured: @escaping @MainActor (MirroringScrollService.SequenceFrame) -> Void = { _ in },
        onScrollStep: @escaping @MainActor (MirroringScrollService.ScrollStep) -> Void = { _ in }
    ) async throws -> Result {
        let correlationID = requestID ?? "ui-\(UUID().uuidString)"
        iphonePageLog(correlationID, "capture started entry=\(entryPoint)")
        guard !isCapturing else {
            iphonePageLog(correlationID, "capture rejected reason=capture_in_progress")
            throw CaptureError.captureInProgress
        }
        let state = await windowService.inspect()
        guard case let .windowAvailable(descriptor) = state else {
            iphonePageLog(correlationID, "capture rejected state=\(diagnosticStateName(state))")
            throw CaptureError.windowUnavailable(state)
        }
        iphonePageLog(correlationID, "window available id=\(descriptor.id) size=\(descriptor.sizeDescription)")

        isCapturing = true
        defer { isCapturing = false }

        let sequence: MirroringScrollService.SequenceResult
        do {
            sequence = try await scrollService.captureSequence(
                descriptor: descriptor,
                windowService: windowService,
                captureService: captureService,
                // Long screenshots use the scroll service's internal safety limits;
                // this value is intentionally ignored for `.scrollingScreenshot`.
                maximumFrameCount: 1,
                mode: .scrollingScreenshot,
                timing: timing,
                maximumDuration: maximumDuration,
                diagnosticID: correlationID,
                captureEntry: entryPoint,
                onFrameCaptured: onFrameCaptured,
                onScrollStep: onScrollStep
            )
        } catch {
            iphonePageLog(correlationID, "capture failed error=\(error.localizedDescription)")
            throw error
        }
        iphonePageLog(
            correlationID,
            "capture finished stop=\(sequence.stopReason.code) frames=\(sequence.frames.count) steps=\(sequence.scrollSteps.count)"
        )

        do {
            let stitched = try stitchingService.stitch(
                frames: sequence.frames,
                stopReason: sequence.stopReason
            )
            iphonePageLog(
                correlationID,
                "stitch succeeded stitchedFrames=\(stitched.quality.stitchedFrameCount) inputFrames=\(stitched.quality.inputFrameCount) completeness=\(stitched.quality.completeness.rawValue)"
            )
            return Result(sequence: sequence, stitchedImage: stitched, stitchingError: nil)
        } catch {
            // Keep the acquired raw frames in `sequence`; callers can expose a
            // safe diagnostic without pretending that a long image was made.
            iphonePageLog(correlationID, "stitch failed error=\(error.localizedDescription)")
            return Result(
                sequence: sequence,
                stitchedImage: nil,
                stitchingError: error.localizedDescription
            )
        }
    }

    private func diagnosticStateName(_ state: MirroringWindowService.State) -> String {
        switch state {
        case .screenRecordingPermissionRequired: "screen_recording_permission_required"
        case .mirroringNotRunning: "mirroring_not_running"
        case .mirroringNotConnected: "mirroring_not_connected"
        case .windowUnavailable: "window_unavailable"
        case .windowAvailable: "window_available"
        }
    }
}

private func iphonePageLog(_ requestID: String, _ message: String) {
    NSLog("[iPhonePage][%@] %@", requestID, message)
}
