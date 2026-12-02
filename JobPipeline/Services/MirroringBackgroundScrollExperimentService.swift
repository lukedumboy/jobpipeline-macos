#if DEBUG
import AppKit
import CoreGraphics
import Darwin
import Foundation

/// Debug-only proof of concept for one directed WindowServer wheel event.
///
/// This is intentionally isolated from the normal capture path. It never
/// activates iPhone Mirroring, warps the pointer, posts a HID event, or retries.
/// The event-record approach was independently implemented after researching
/// the MIT-licensed Vist233/iphone-mirror-mcp and phone-harness projects.
@MainActor
final class MirroringBackgroundScrollExperimentService {
    struct Result {
        let experimentID: String
        let mirroringPID: pid_t
        let targetPoint: CGPoint
        let frontmostBefore: String
        let frontmostAfter: String
        let pointerBefore: CGPoint
        let pointerAfter: CGPoint
        let eventStatus: Int32
        let imageDifference: Int
        let pageChanged: Bool
        let estimatedVerticalDisplacement: Int?
        let elapsedMilliseconds: Int
    }

    enum ExperimentError: LocalizedError {
        case jobPipelineStillFrontmost
        case mirroringIsFrontmost
        case windowOccluded(String?)
        case windowUnavailable
        case privateAPINotAvailable(String)
        case invalidEventRecordLength(UInt32)
        case eventSubmissionFailed(Int32)

        var errorDescription: String? {
            switch self {
            case .jobPipelineStillFrontmost:
                "倒计时结束后 JobPipeline 仍在前台。请重新开始实验并切换到 ChatGPT、Xcode 或其他非镜像应用。"
            case .mirroringIsFrontmost:
                "iPhone Mirroring 当前在前台；本实验只验证不激活镜像的后台滚动。"
            case let .windowOccluded(owner):
                "镜像窗口被\(owner ?? "其他窗口")完全遮挡，未发送滚动事件。"
            case .windowUnavailable:
                "iPhone Mirroring 窗口已不可用。"
            case let .privateAPINotAvailable(reason):
                "无法加载后台实验所需的 WindowServer 接口：\(reason)"
            case let .invalidEventRecordLength(length):
                "滚动事件记录的长度异常（\(length)），未发送事件。"
            case let .eventSubmissionFailed(status):
                "WindowServer 拒绝后台滚动事件（状态 \(status)）。"
            }
        }
    }

    private let settlingMilliseconds = 650
    private let imageDifferenceThreshold = 32 * 32 * 4 * 4
    private let eventRecordLength: UInt32 = 0xf8
    private let eventRecordLengthOffset = 0x04
    private let eventRecordPointOffset = 0x10
    private let eventRecordWindowLocationOffset = 0x20

    private typealias MainConnectionFunction = @convention(c) () -> UInt32
    private typealias EventRecordPointerFunction = @convention(c) (UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?
    private typealias PostEventRecordFunction = @convention(c) (UInt32, UnsafeMutableRawPointer?, UInt32, UInt32) -> Int32

    private var skyLightHandle: UnsafeMutableRawPointer?
    private var mainConnection: MainConnectionFunction?
    private var eventRecordPointer: EventRecordPointerFunction?
    private var postEventRecord: PostEventRecordFunction?

    func run(
        descriptor: MirroringWindowService.WindowDescriptor,
        windowService: MirroringWindowService,
        captureService: MirroringCaptureService
    ) async throws -> Result {
        let experimentID = "background-scroll-\(UUID().uuidString)"
        let startedAt = Date()
        guard let mirroring = windowService.mirroringApplication() else {
            backgroundLog(experimentID, "rejected reason=mirroring_app_unavailable")
            throw ExperimentError.windowUnavailable
        }
        guard let pointerBefore = CGEvent(source: nil)?.location else {
            throw MirroringScrollError.pointerLocationUnavailable
        }
        let frontmostBeforeApplication = NSWorkspace.shared.frontmostApplication
        let frontmostBefore = frontmostBeforeApplication?.bundleIdentifier ?? "none"
        backgroundLog(
            experimentID,
            "started mirroring_pid=\(mirroring.processIdentifier) frontmost_before=\(frontmostBefore) pointer_before=(\(Int(pointerBefore.x)),\(Int(pointerBefore.y)))"
        )

        guard frontmostBeforeApplication?.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            throw ExperimentError.jobPipelineStillFrontmost
        }
        guard frontmostBeforeApplication?.processIdentifier != mirroring.processIdentifier else {
            throw ExperimentError.mirroringIsFrontmost
        }
        let targetPoint: CGPoint
        switch windowService.backgroundScrollVisibility(for: descriptor) {
        case let .visible(point):
            targetPoint = point
        case let .occluded(owner):
            backgroundLog(experimentID, "rejected reason=window_occluded owner=\(owner ?? "unknown")")
            throw ExperimentError.windowOccluded(owner)
        case .unavailable:
            backgroundLog(experimentID, "rejected reason=window_unavailable")
            throw ExperimentError.windowUnavailable
        }
        try loadSkyLightIfNeeded()
        let beforeFrame = try await captureService.capture(window: descriptor, using: windowService, timeoutMilliseconds: 5_000)

        // Re-check immediately before delivery. The test never changes focus,
        // so any focus or coverage change belongs to the user or the system.
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == frontmostBeforeApplication?.processIdentifier else {
            backgroundLog(experimentID, "rejected reason=frontmost_changed_before_post")
            throw ExperimentError.jobPipelineStillFrontmost
        }
        guard case .visible = windowService.backgroundScrollVisibility(for: descriptor) else {
            backgroundLog(experimentID, "rejected reason=window_occluded_before_post")
            throw ExperimentError.windowOccluded(nil)
        }

        let eventStatus = try postDirectedWheel(
            to: targetPoint,
            in: descriptor.bounds,
            delta: -80
        )
        backgroundLog(
            experimentID,
            "event target=(\(Int(targetPoint.x)),\(Int(targetPoint.y))) delta=-80 status=\(eventStatus)"
        )
        guard eventStatus == 0 else { throw ExperimentError.eventSubmissionFailed(eventStatus) }
        try await Task.sleep(for: .milliseconds(settlingMilliseconds))
        let afterFrame = try await captureService.capture(window: descriptor, using: windowService, timeoutMilliseconds: 5_000)
        let pointerAfter = CGEvent(source: nil)?.location ?? pointerBefore
        let difference = imageDifference(from: beforeFrame.cgImage, to: afterFrame.cgImage)
        let displacement = estimatedDisplacement(from: beforeFrame.cgImage, to: afterFrame.cgImage)
        let pageChanged = difference > imageDifferenceThreshold
        let frontmostAfter = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none"
        let elapsedMilliseconds = Int(Date().timeIntervalSince(startedAt) * 1_000)
        backgroundLog(
            experimentID,
            "result frontmost_after=\(frontmostAfter) pointer_after=(\(Int(pointerAfter.x)),\(Int(pointerAfter.y))) image_difference=\(difference) page_changed=\(pageChanged) estimated_displacement=\(displacement.map(String.init) ?? "nil") elapsed_ms=\(elapsedMilliseconds)"
        )
        return Result(
            experimentID: experimentID,
            mirroringPID: mirroring.processIdentifier,
            targetPoint: targetPoint,
            frontmostBefore: frontmostBefore,
            frontmostAfter: frontmostAfter,
            pointerBefore: pointerBefore,
            pointerAfter: pointerAfter,
            eventStatus: eventStatus,
            imageDifference: difference,
            pageChanged: pageChanged,
            estimatedVerticalDisplacement: displacement,
            elapsedMilliseconds: elapsedMilliseconds
        )
    }

    private func loadSkyLightIfNeeded() throws {
        if mainConnection != nil, eventRecordPointer != nil, postEventRecord != nil { return }
        guard let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY) else {
            throw ExperimentError.privateAPINotAvailable("SkyLight.framework 不可加载")
        }
        guard let connectionSymbol = dlsym(handle, "SLSMainConnectionID"),
              let pointerSymbol = dlsym(handle, "SLEventRecordPointer"),
              let postSymbol = dlsym(handle, "SLSPostEventRecord") else {
            throw ExperimentError.privateAPINotAvailable("所需符号不存在")
        }
        skyLightHandle = handle // Keep the symbols valid for this app session.
        mainConnection = unsafeBitCast(connectionSymbol, to: MainConnectionFunction.self)
        eventRecordPointer = unsafeBitCast(pointerSymbol, to: EventRecordPointerFunction.self)
        postEventRecord = unsafeBitCast(postSymbol, to: PostEventRecordFunction.self)
    }

    private func postDirectedWheel(to point: CGPoint, in bounds: CGRect, delta: Int32) throws -> Int32 {
        guard let mainConnection, let eventRecordPointer, let postEventRecord,
              let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: delta, wheel2: 0, wheel3: 0) else {
            throw ExperimentError.privateAPINotAvailable("无法创建定向滚动事件")
        }
        event.location = point
        let eventObject: AnyObject = event
        guard let record = eventRecordPointer(Unmanaged.passUnretained(eventObject).toOpaque()) else {
            throw ExperimentError.privateAPINotAvailable("无法取得滚动事件记录")
        }
        var length: UInt32 = 0
        memcpy(&length, record.advanced(by: eventRecordLengthOffset), MemoryLayout<UInt32>.size)
        guard length == eventRecordLength else { throw ExperimentError.invalidEventRecordLength(length) }
        var globalX = point.x
        var globalY = point.y
        var localX = point.x - bounds.minX
        var localY = point.y - bounds.minY
        memcpy(record.advanced(by: eventRecordPointOffset), &globalX, MemoryLayout<Double>.size)
        memcpy(record.advanced(by: eventRecordPointOffset + MemoryLayout<Double>.size), &globalY, MemoryLayout<Double>.size)
        memcpy(record.advanced(by: eventRecordWindowLocationOffset), &localX, MemoryLayout<Double>.size)
        memcpy(record.advanced(by: eventRecordWindowLocationOffset + MemoryLayout<Double>.size), &localY, MemoryLayout<Double>.size)
        return postEventRecord(mainConnection(), record, eventRecordLength, 0)
    }

    private func imageDifference(from before: CGImage, to after: CGImage) -> Int {
        guard let beforePixels = thumbnailPixels(for: before), let afterPixels = thumbnailPixels(for: after) else { return .max }
        return zip(beforePixels, afterPixels).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
    }

    private func estimatedDisplacement(from before: CGImage, to after: CGImage) -> Int? {
        let configuration = MirroringFrameOverlapMatcher.Configuration(
            topExclusion: Int(CGFloat(before.height) * 0.12),
            bottomExclusion: Int(CGFloat(before.height) * 0.16),
            minimumDisplacement: 2,
            maximumDisplacement: Int(CGFloat(before.height) * 0.78)
        )
        guard case let .success(match) = MirroringFrameOverlapMatcher.match(previous: before, current: after, configuration: configuration) else {
            return nil
        }
        return match.displacement
    }

    private func thumbnailPixels(for image: CGImage) -> [UInt8]? {
        let width = 64
        let height = 64
        var pixels = [UInt8](repeating: 0, count: width * height)
        guard let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
            return nil
        }
        let source = CGRect(x: image.width * 8 / 100, y: image.height * 12 / 100, width: image.width * 84 / 100, height: image.height * 72 / 100)
        context.interpolationQuality = .none
        guard let body = image.cropping(to: source) else { return nil }
        context.draw(body, in: CGRect(x: 0, y: 0, width: width, height: height))
        return pixels
    }

    private func backgroundLog(_ experimentID: String, _ message: String) {
        NSLog("[iPhoneBackgroundExperiment][\(experimentID)] \(message)")
    }
}
#endif
