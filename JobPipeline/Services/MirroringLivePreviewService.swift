import AppKit
import Combine
import CoreImage
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import OSLog
import ScreenCaptureKit

private let livePreviewLogger = Logger(
    subsystem: "com.example.JobPipeline",
    category: "MirroringLivePreview"
)

/// Low-resolution, latest-frame-only ScreenCaptureKit preview for iPhone
/// Mirroring. It intentionally does not share data with high-resolution capture
/// frames or OCR.
@MainActor
final class MirroringLivePreviewService: NSObject, ObservableObject, SCStreamOutput, SCStreamDelegate {
    enum State: Equatable {
        case stopped
        case starting
        case running
        case permissionRequired
        case unavailable(String)
        case failed(String)

        var title: String {
            switch self {
            case .stopped: "实时预览未启动"
            case .starting: "正在启动实时预览…"
            case .running: "实时预览运行中"
            case .permissionRequired: "需要屏幕录制权限"
            case let .unavailable(message), let .failed(message): message
            }
        }
    }

    @Published private(set) var state: State = .stopped
    @Published private(set) var image: NSImage?
    @Published private(set) var imageSize: CGSize?
    @Published private(set) var lastFrameAt: Date?

    private let outputQueue = DispatchQueue(label: "com.example.JobPipeline.mirroring-live-preview", qos: .userInitiated)
    nonisolated private let ciContext = CIContext(options: [.cacheIntermediates: false])
    /// ScreenCaptureKit can deliver frames faster than SwiftUI needs to render
    /// them. Keep only the latest frame so a backgrounded app cannot accumulate
    /// a main-actor task for every video frame.
    nonisolated private let frameMailbox = LatestFrameMailbox()
#if DEBUG
    nonisolated private let diagnostics = LivePreviewDiagnostics()
#endif
    private var stream: SCStream?
    private var windowID: CGWindowID?
    private var configuredWindowSize: CGSize?

    func start(
        descriptor: MirroringWindowService.WindowDescriptor,
        using windowService: MirroringWindowService
    ) async {
        guard CGPreflightScreenCaptureAccess() else {
            await stop()
            state = .permissionRequired
            return
        }
        if stream != nil, windowID == descriptor.id, configuredWindowSize == descriptor.bounds.size {
            return
        }
        if stream != nil {
            livePreviewLogger.notice("Reconfiguring live preview stream for a changed mirroring window")
        }
        await stop()
        state = .starting
        image = nil
        imageSize = nil

        do {
            let window = try await windowService.shareableWindow(for: descriptor)
            let filter = SCContentFilter(desktopIndependentWindow: window)
            let configuration = SCStreamConfiguration()
            let scale = max(CGFloat(filter.pointPixelScale), 1)
            configuration.width = max(Int((descriptor.bounds.width * scale).rounded(.up)), 1)
            configuration.height = max(Int((descriptor.bounds.height * scale).rounded(.up)), 1)
            configuration.minimumFrameInterval = CMTime(value: 1, timescale: 60)
            configuration.queueDepth = 3
            configuration.pixelFormat = kCVPixelFormatType_32BGRA
            configuration.showsCursor = false
            configuration.capturesAudio = false

            let newStream = SCStream(filter: filter, configuration: configuration, delegate: self)
            try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: outputQueue)
            stream = newStream
            windowID = descriptor.id
            configuredWindowSize = descriptor.bounds.size
            try await newStream.startCapture()
            state = .running
#if DEBUG
            diagnostics.reset()
#endif
            livePreviewLogger.notice(
                "Live preview stream started: target=\(configuration.width)x\(configuration.height), fps=60"
            )
        } catch {
            stream = nil
            windowID = nil
            configuredWindowSize = nil
            state = .failed("实时预览无法启动：\(error.localizedDescription)")
            livePreviewLogger.error("Live preview stream failed to start")
        }
    }

    func setUnavailable(_ message: String) async {
        await stop()
        state = .unavailable(message)
    }

    /// Diagnostics only; capture deliberately continues while JobPipeline is
    /// not frontmost so the mirror can be operated in its own window.
    func recordApplicationActivity(isActive: Bool) {
#if DEBUG
        diagnostics.recordApplicationActivity(isActive: isActive)
#endif
    }

    func stop() async {
        let activeStream = stream
        stream = nil
        windowID = nil
        configuredWindowSize = nil
        clearPreviewFrame()
        guard let activeStream else {
            if case .starting = state { state = .stopped }
            return
        }
        do {
            try await activeStream.stopCapture()
        } catch {
            // The stream may already have stopped because the mirror disappeared.
            livePreviewLogger.error("Live preview stream reported an error while stopping")
        }
        state = .stopped
        livePreviewLogger.notice("Live preview stream stopped")
    }

    nonisolated func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of outputType: SCStreamOutputType
    ) {
        guard outputType == .screen, CMSampleBufferIsValid(sampleBuffer) else {
            return
        }

        let frameStatus = (CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first?[.status] as? Int
#if DEBUG
        let presentationTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
#endif
        guard frameStatus == SCFrameStatus.complete.rawValue,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        guard let cgImage = ciContext.createCGImage(ciImage, from: ciImage.extent) else { return }
#if DEBUG
        if diagnostics.isEnabled {
            diagnostics.recordReceived(
               status: frameStatus,
               presentationTime: presentationTime,
               fingerprint: debugFingerprint(of: cgImage)
            )
        }
#endif
        let frame = LatestFrameMailbox.Frame(
            image: cgImage,
            receivedAt: Date(),
            sourceID: ObjectIdentifier(stream)
        )
        guard frameMailbox.store(frame) else { return }
        Task { @MainActor [weak self] in
            self?.publishLatestFrame()
        }
    }

    @objc nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor [weak self] in
            guard let self, self.stream === stream else { return }
            self.stream = nil
            self.windowID = nil
            self.configuredWindowSize = nil
            self.clearPreviewFrame()
            self.state = .failed("镜像连接已中断。")
            livePreviewLogger.error("Live preview stream stopped with an error")
        }
    }

    private func publishLatestFrame() {
        guard let activeStream = stream else {
            frameMailbox.clear()
            return
        }
        guard let frame = frameMailbox.takeLatest(for: ObjectIdentifier(activeStream)) else { return }
        image = NSImage(cgImage: frame.image, size: .init(width: frame.image.width, height: frame.image.height))
        imageSize = .init(width: frame.image.width, height: frame.image.height)
        lastFrameAt = frame.receivedAt
#if DEBUG
        diagnostics.recordPublished()
#endif
    }

    private func clearPreviewFrame() {
        frameMailbox.clear()
        image = nil
        imageSize = nil
        lastFrameAt = nil
    }
}

#if DEBUG
nonisolated private func debugFingerprint(of image: CGImage) -> UInt64 {
    guard let data = image.dataProvider?.data else { return 0 }
    let count = CFDataGetLength(data)
    guard count > 0, let bytes = CFDataGetBytePtr(data) else { return 0 }
    let stride = max(count / 64, 1)
    var hash: UInt64 = 1_469_598_103_934_665_603
    var index = 0
    while index < count {
        hash ^= UInt64(bytes[index])
        hash &*= 1_099_511_628_211
        index += stride
    }
    return hash
}
#endif

/// Thread-safe, one-frame handoff from ScreenCaptureKit's output queue to the
/// main actor. It deliberately has no history buffer.
private final class LatestFrameMailbox: @unchecked Sendable {
    struct Frame: @unchecked Sendable {
        let image: CGImage
        let receivedAt: Date
        let sourceID: ObjectIdentifier

        nonisolated init(image: CGImage, receivedAt: Date, sourceID: ObjectIdentifier) {
            self.image = image
            self.receivedAt = receivedAt
            self.sourceID = sourceID
        }
    }

    private let lock = NSLock()
    nonisolated(unsafe) private var latest: Frame?
    nonisolated(unsafe) private var publishScheduled = false

    nonisolated init() {}

    /// Returns true only when the caller needs to schedule one main-actor
    /// publication. Newer frames replace an unpublished frame in place.
    nonisolated func store(_ frame: Frame) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        latest = frame
        guard !publishScheduled else { return false }
        publishScheduled = true
        return true
    }

    /// If an older stream scheduled the main-actor handoff after a replacement
    /// stream began, discard that stale frame instead of publishing it.
    nonisolated func takeLatest(for sourceID: ObjectIdentifier) -> Frame? {
        lock.lock()
        defer { lock.unlock() }
        publishScheduled = false
        guard let latest, latest.sourceID == sourceID else {
            self.latest = nil
            return nil
        }
        self.latest = nil
        return latest
    }

    nonisolated func clear() {
        lock.lock()
        latest = nil
        publishScheduled = false
        lock.unlock()
    }
}

#if DEBUG
private final class LivePreviewDiagnostics: @unchecked Sendable {
    private let lock = NSLock()
    /// Opt in from the Xcode Run scheme with
    /// `JOBPIPELINE_LIVE_PREVIEW_PERFORMANCE_LOGGING=1` when diagnosing delivery.
    /// Normal Debug runs keep the counters available without continuously logging.
    nonisolated private let enabled =
        ProcessInfo.processInfo.environment["JOBPIPELINE_LIVE_PREVIEW_PERFORMANCE_LOGGING"] == "1"
    nonisolated private let logger = Logger(
        subsystem: "com.example.JobPipeline",
        category: "MirroringLivePreviewPerformance"
    )
    nonisolated(unsafe) private var intervalStart = Date()
    nonisolated(unsafe) private var receivedCount = 0
    nonisolated(unsafe) private var publishedCount = 0
    nonisolated(unsafe) private var lastStatus: Int?
    nonisolated(unsafe) private var lastPresentationTime: CMTime = .invalid
    nonisolated(unsafe) private var lastFingerprint: UInt64?
    nonisolated(unsafe) private var changedFrameCount = 0
    nonisolated(unsafe) private var appIsActive = true

    nonisolated init() {}

    nonisolated var isEnabled: Bool { enabled }

    nonisolated func reset() {
        lock.lock()
        intervalStart = Date()
        receivedCount = 0
        publishedCount = 0
        lastStatus = nil
        lastPresentationTime = .invalid
        lastFingerprint = nil
        changedFrameCount = 0
        lock.unlock()
    }

    nonisolated func recordApplicationActivity(isActive: Bool) {
        guard enabled else { return }
        lock.lock()
        appIsActive = isActive
        lock.unlock()
    }

    nonisolated func recordReceived(status: Int?, presentationTime: CMTime, fingerprint: UInt64) {
        guard enabled else { return }
        lock.lock()
        defer { lock.unlock() }
        receivedCount += 1
        lastStatus = status
        lastPresentationTime = presentationTime
        if lastFingerprint != fingerprint { changedFrameCount += 1 }
        lastFingerprint = fingerprint
        let now = Date()
        guard now.timeIntervalSince(intervalStart) >= 10 else { return }
        let elapsed = max(now.timeIntervalSince(intervalStart), 0.001)
        let presentation = lastPresentationTime.isValid
            ? String(format: "%.3f", CMTimeGetSeconds(lastPresentationTime))
            : "n/a"
        let summary = String(
            format: "source=%.1f/s published=%.1f/s changed=%.1f/s active=%@ status=%@ pts=%@",
            Double(receivedCount) / elapsed,
            Double(publishedCount) / elapsed,
            Double(changedFrameCount) / elapsed,
            appIsActive ? "yes" : "no",
            lastStatus.map(String.init) ?? "none",
            presentation
        )
        intervalStart = now
        receivedCount = 0
        publishedCount = 0
        changedFrameCount = 0
        logger.debug("Live preview performance: \(summary, privacy: .public)")
    }

    nonisolated func recordPublished() {
        guard enabled else { return }
        lock.lock()
        publishedCount += 1
        lock.unlock()
    }
}
#endif
