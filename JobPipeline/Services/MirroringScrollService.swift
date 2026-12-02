import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

@MainActor
final class MirroringScrollService {
    enum CaptureMode: String, CaseIterable, Identifiable {
        case scrollingScreenshot
        case multiFrameOCR

        var id: Self { self }

        var title: String {
            switch self {
            case .scrollingScreenshot: "长截图"
            case .multiFrameOCR: "多截图 + OCR"
            }
        }

        var primaryActionTitle: String {
            switch self {
            case .scrollingScreenshot: "采集并拼接长图"
            case .multiFrameOCR: "采集多张截图并识别文字"
            }
        }

        /// This is a desired measured content movement, not a CGEvent unit.
        var targetContentDisplacementFraction: CGFloat {
            switch self {
            case .scrollingScreenshot: 0.58
            case .multiFrameOCR: 0.70
            }
        }

        fileprivate var wheelDelta: Int32 {
            switch self {
            case .scrollingScreenshot: -80
            case .multiFrameOCR: -80
            }
        }
    }

    nonisolated struct Timing: Equatable {
        let activationWaitMilliseconds: Int
        let pointerSettleMilliseconds: Int
        let frameStabilizationMilliseconds: Int

        static let standard = Timing(
            activationWaitMilliseconds: 350,
            pointerSettleMilliseconds: 180,
            frameStabilizationMilliseconds: 650
        )

        static let cautious = Timing(
            activationWaitMilliseconds: 500,
            pointerSettleMilliseconds: 250,
            frameStabilizationMilliseconds: 900
        )
    }

    struct SequenceFrame: Identifiable {
        let index: Int
        let capturedAt: Date
        let frame: MirroringCaptureService.CapturedFrame
        let imageDifferenceFromPrevious: Int?
        let estimatedVerticalDisplacement: Int?
        /// Normalized content area reserved for later overlap matching. It avoids
        /// the fixed top chrome and bottom controls without altering the source image.
        let contentMatchRegion: CGRect
        /// Full-width body region used for output composition. Unlike the match
        /// region, it does not discard horizontal page content.
        let stitchOutputRegion: CGRect

        var id: Int { index }
    }

    enum CaptureStopReason: Equatable {
        case reachedMaximum
        case probableBottom
        case scrollEventUnavailable
        case frameCaptureTimedOut
        case cancelled
        case excessiveScrollDisplacement
        case unreliableImageOverlap
        case reachedSafetyLimit
        case captureTimeLimitReached

        var code: String {
            switch self {
            case .reachedMaximum: "reached_maximum"
            case .probableBottom: "probable_bottom"
            case .scrollEventUnavailable: "scroll_event_unavailable"
            case .frameCaptureTimedOut: "frame_capture_timed_out"
            case .cancelled: "cancelled"
            case .excessiveScrollDisplacement: "excessive_scroll_displacement"
            case .unreliableImageOverlap: "unreliable_image_overlap"
            case .reachedSafetyLimit: "reached_safety_limit"
            case .captureTimeLimitReached: "capture_time_limit_reached"
            }
        }

        var description: String {
            switch self {
            case .reachedMaximum: "已达到本次最大采集帧数。"
            case .probableBottom: "连续两次滚动未检测到正文位移，已判定可能到达底部。"
            case .scrollEventUnavailable: "无法创建滚动事件，采集已停止，结果可能不完整。"
            case .frameCaptureTimedOut: "等待下一帧截图超时，采集已停止，结果可能不完整。"
            case .cancelled: "已取消连续采集。"
            case .excessiveScrollDisplacement: "检测到过大的正文位移，已停止以避免遗漏内容，结果可能不完整。"
            case .unreliableImageOverlap: "无法确认相邻截图的图像重叠，已停止以避免错误拼接，结果可能不完整。"
            case .reachedSafetyLimit: "已达到长截图内部安全上限，未确认到达页面底部，结果可能不完整。"
            case .captureTimeLimitReached: "已达到本次采集的时间上限，未确认到达页面底部，结果可能不完整。"
            }
        }
    }

    struct SequenceResult {
        let mode: CaptureMode
        let frames: [SequenceFrame]
        let scrollSteps: [ScrollStep]
        let stopReason: CaptureStopReason
        let timing: Timing
        let targetWindowBounds: CGRect
        let targetPoint: CGPoint
    }

    struct ScrollStep: Identifiable {
        let attemptIndex: Int
        let attemptedAt: Date
        let imageDifference: Int
        let pageChanged: Bool
        let estimatedVerticalDisplacement: Int?
        let targetContentDisplacementFraction: CGFloat

        var id: Int { attemptIndex }
    }

    #if DEBUG
    /// A one-step input experiment. These modes deliberately do not change the
    /// production capture sequence or its retry behaviour.
    enum ScrollExperimentMode: String, CaseIterable, Identifiable {
        case scrollOnly
        case syntheticMouseMovedAndScroll
        case currentBaseline

        var id: Self { self }

        var title: String {
            switch self {
            case .scrollOnly: "A · 仅滚轮"
            case .syntheticMouseMovedAndScroll: "B · 模拟 MouseMoved + 滚轮"
            case .currentBaseline: "C · 当前基线"
            }
        }

        var diagnosticName: String {
            switch self {
            case .scrollOnly: "scroll_only"
            case .syntheticMouseMovedAndScroll: "synthetic_mouse_moved_and_scroll"
            case .currentBaseline: "current_baseline"
            }
        }
    }

    struct ScrollExperimentResult {
        let mode: ScrollExperimentMode
        let mirroringPID: pid_t
        let frontmostBefore: String
        let frontmostAfter: String
        let pointerBefore: CGPoint
        let pointerAfter: CGPoint
        let targetPoint: CGPoint
        let eventCreated: Bool
        let eventPosted: Bool
        let imageDifference: Int
        let pageChanged: Bool
        let estimatedVerticalDisplacement: Int?
        let elapsedMilliseconds: Int
    }
    #endif
    enum AccessibilityPermission: Equatable {
        case authorized
        case notAuthorized
        case statusUnavailable(String)

        var isAuthorized: Bool {
            if case .authorized = self { return true }
            return false
        }

        var description: String {
            switch self {
            case .authorized: "已允许"
            case .notAuthorized: "未授权"
            case let .statusUnavailable(message): "状态检测异常：\(message)"
            }
        }
    }

    private let imageDifferenceThreshold = 32 * 32 * 4 * 4
    private let frameCaptureTimeoutMilliseconds = 5_000
    private let scrollingScreenshotSafetyFrameCount = 80
    private let scrollingScreenshotSafetyOutputHeight = 30_000

    func requestAccessibilityAccess() {
        AXIsProcessTrustedWithOptions([
            kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true
        ] as CFDictionary)
    }

    func accessibilityPermission() -> AccessibilityPermission {
        guard Bundle.main.bundleIdentifier != nil else {
            return .statusUnavailable("当前进程没有 Bundle Identifier。")
        }
        return AXIsProcessTrusted() ? .authorized : .notAuthorized
    }

    func openAccessibilitySettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") else { return }
        NSWorkspace.shared.open(url)
    }

    #if DEBUG
    /// Performs exactly one scroll attempt for a manually selected experiment.
    /// It intentionally has no bottom retry, no frame retention, and no
    /// stitching. Production page capture continues to use `captureSequence`.
    func runScrollExperiment(
        mode: ScrollExperimentMode,
        descriptor: MirroringWindowService.WindowDescriptor,
        windowService: MirroringWindowService,
        captureService: MirroringCaptureService,
        timing: Timing = .standard
    ) async throws -> ScrollExperimentResult {
        let testID = "scroll-experiment-\(UUID().uuidString)"
        let startedAt = Date()
        do {
            guard accessibilityPermission().isAuthorized else {
                iphoneScrollExperimentLog(testID, "rejected error_code=accessibility_permission_required")
                throw MirroringScrollError.accessibilityPermissionRequired
            }
            guard let mirroringApplication = windowService.mirroringApplication() else {
                iphoneScrollExperimentLog(testID, "rejected error_code=mirroring_app_unavailable")
                throw MirroringWindowError.windowNoLongerAvailable
            }
            guard let pointerBefore = CGEvent(source: nil)?.location else {
                iphoneScrollExperimentLog(testID, "rejected error_code=pointer_location_unavailable")
                throw MirroringScrollError.pointerLocationUnavailable
            }

        let priorApplication = NSWorkspace.shared.frontmostApplication
        let targetPoint = contentPoint(in: descriptor.bounds)
        iphoneScrollExperimentLog(
            testID,
            "started test_mode=\(mode.diagnosticName) mirroring_pid=\(mirroringApplication.processIdentifier) frontmost_before=\(priorApplication?.bundleIdentifier ?? "none") pointer_before=(\(Int(pointerBefore.x)),\(Int(pointerBefore.y))) target_point=(\(Int(targetPoint.x)),\(Int(targetPoint.y)))"
        )

        // The experiment measures input delivery after the same cooperative
        // activation requirement as page capture. If focus cannot be proven,
        // no input event is posted and the outcome is not called a scroll failure.
        try await activateMirroringApplication(
            mirroringApplication,
            timing: timing,
            diagnosticID: testID
        )
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == mirroringApplication.processIdentifier else {
            iphoneScrollExperimentLog(testID, "rejected error_code=mirroring_activation_failed")
            throw MirroringScrollError.mirroringActivationFailed
        }
        iphoneScrollExperimentLog(
            testID,
            "activation confirmed frontmost_after_activation=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none") pid=\(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0)"
        )

        defer {
            _ = CGWarpMouseCursorPosition(pointerBefore)
            // This experiment explicitly activated Mirroring, so restore the
            // app that initiated it when it is still a separate live process.
            let restored = priorApplication?.processIdentifier != mirroringApplication.processIdentifier
                ? priorApplication?.activate(options: []) ?? false
                : false
            iphoneScrollExperimentLog(testID, "cleanup pointer_restored=true frontmost_restore_requested=\(priorApplication?.bundleIdentifier ?? "none") restore_result=\(restored)")
        }

        let beforeFrame = try await captureService.capture(
            window: descriptor,
            using: windowService,
            timeoutMilliseconds: frameCaptureTimeoutMilliseconds
        )

        switch mode {
        case .scrollOnly:
            break
        case .syntheticMouseMovedAndScroll:
            postMouseMoved(to: targetPoint, deltaX: 2, deltaY: 2)
            try await wait(milliseconds: timing.pointerSettleMilliseconds)
        case .currentBaseline:
            guard CGWarpMouseCursorPosition(targetPoint) == .success else {
                iphoneScrollExperimentLog(testID, "failed error_code=pointer_move_failed")
                throw MirroringScrollError.pointerMoveFailed
            }
            try await wait(milliseconds: timing.pointerSettleMilliseconds)
            postMouseMoved(
                to: boundedNudge(from: targetPoint, in: descriptor.bounds),
                deltaX: 2,
                deltaY: 2
            )
            try await wait(milliseconds: timing.pointerSettleMilliseconds)
        }

        let eventCreated = postScroll(at: targetPoint, delta: CaptureMode.scrollingScreenshot.wheelDelta)
        let pointerAfterEvent = CGEvent(source: nil)?.location ?? pointerBefore
        iphoneScrollExperimentLog(
            testID,
            "event test_mode=\(mode.diagnosticName) event_created=\(eventCreated) event_posted=\(eventCreated) pointer_after_event=(\(Int(pointerAfterEvent.x)),\(Int(pointerAfterEvent.y)))"
        )
        guard eventCreated else {
            throw MirroringScrollError.scrollEventCreationFailed
        }
        try await wait(milliseconds: timing.frameStabilizationMilliseconds)

        let afterFrame = try await captureService.capture(
            window: descriptor,
            using: windowService,
            timeoutMilliseconds: frameCaptureTimeoutMilliseconds
        )
        let difference = imageDifference(
            from: beforeFrame.cgImage,
            to: afterFrame.cgImage,
            normalizedRegion: normalizedContentMatchRegion
        )
        let pageChanged = difference > imageDifferenceThreshold
        let displacement = estimatedVerticalDisplacement(
            from: beforeFrame.cgImage,
            to: afterFrame.cgImage,
            normalizedRegion: normalizedContentMatchRegion
        )
        let frontmostAfter = NSWorkspace.shared.frontmostApplication
        let elapsedMilliseconds = Int(Date().timeIntervalSince(startedAt) * 1_000)
        iphoneScrollExperimentLog(
            testID,
            "result test_mode=\(mode.diagnosticName) mirroring_pid=\(mirroringApplication.processIdentifier) frontmost_after=\(frontmostAfter?.bundleIdentifier ?? "none") pointer_after=(\(Int(pointerAfterEvent.x)),\(Int(pointerAfterEvent.y))) image_difference=\(difference) page_changed=\(pageChanged) estimated_displacement=\(displacement.map(String.init) ?? "nil") elapsed_ms=\(elapsedMilliseconds)"
        )
        return ScrollExperimentResult(
            mode: mode,
            mirroringPID: mirroringApplication.processIdentifier,
            frontmostBefore: priorApplication?.bundleIdentifier ?? "none",
            frontmostAfter: frontmostAfter?.bundleIdentifier ?? "none",
            pointerBefore: pointerBefore,
            pointerAfter: pointerAfterEvent,
            targetPoint: targetPoint,
            eventCreated: true,
            eventPosted: true,
            imageDifference: difference,
            pageChanged: pageChanged,
            estimatedVerticalDisplacement: displacement,
            elapsedMilliseconds: elapsedMilliseconds
        )
        } catch {
            iphoneScrollExperimentLog(
                testID,
                "failed test_mode=\(mode.diagnosticName) error_code=\(scrollExperimentErrorCode(error))"
            )
            throw error
        }
    }
    #endif

    /// Captures an initial source-resolution frame, then repeats the verified C
    /// sequence. Every additional frame is accepted only after a visible change
    /// inside the normalized content region, so reaching the bottom terminates
    /// safely instead of sending unbounded scroll events.
    func captureSequence(
        descriptor: MirroringWindowService.WindowDescriptor,
        windowService: MirroringWindowService,
        captureService: MirroringCaptureService,
        maximumFrameCount: Int,
        mode: CaptureMode,
        timing: Timing = .standard,
        maximumDuration: Duration? = nil,
        diagnosticID: String? = nil,
        captureEntry: String = "ui",
        onFrameCaptured: @MainActor (SequenceFrame) -> Void,
        onScrollStep: @MainActor (ScrollStep) -> Void
    ) async throws -> SequenceResult {
        let diagnosticID = diagnosticID ?? "scroll-\(UUID().uuidString)"
        iphonePageScrollLog(diagnosticID, "scroll sequence started entry=\(captureEntry) mode=\(mode.rawValue)")
        guard accessibilityPermission().isAuthorized else {
            iphonePageScrollLog(diagnosticID, "scroll sequence rejected reason=accessibility_permission_required")
            throw MirroringScrollError.accessibilityPermissionRequired
        }
        guard maximumFrameCount >= 1 else {
            throw MirroringScrollError.invalidMaximumFrameCount
        }
        guard let priorPointer = CGEvent(source: nil)?.location else {
            throw MirroringScrollError.pointerLocationUnavailable
        }
        guard let mirroringApplication = windowService.mirroringApplication() else {
            iphonePageScrollLog(diagnosticID, "scroll sequence failed reason=mirroring_app_unavailable")
            throw MirroringWindowError.windowNoLongerAvailable
        }

        let priorApplication = NSWorkspace.shared.frontmostApplication
        iphonePageScrollLog(
            diagnosticID,
            "activation before=\(priorApplication?.bundleIdentifier ?? "none") mirroring=\(mirroringApplication.bundleIdentifier ?? "none")"
        )
        let targetPoint = contentPoint(in: descriptor.bounds)
        let matchRegion = normalizedContentMatchRegion
        let stitchOutputRegion = normalizedStitchOutputRegion
        let effectiveMaximumFrameCount = mode == .scrollingScreenshot
            ? scrollingScreenshotSafetyFrameCount
            : maximumFrameCount
        let clock = ContinuousClock()
        let deadline = maximumDuration.map { clock.now.advanced(by: $0) }
        defer {
            _ = CGWarpMouseCursorPosition(priorPointer)
            let restoreSucceeded: Bool
            if let priorApplication, priorApplication.processIdentifier != mirroringApplication.processIdentifier {
                restoreSucceeded = priorApplication.activate(options: [])
            } else {
                restoreSucceeded = false
            }
            iphonePageScrollLog(
                diagnosticID,
                "scroll sequence cleanup restore_requested=\(priorApplication?.bundleIdentifier ?? "none") restore_result=\(restoreSucceeded)"
            )
        }

        try Task.checkCancellation()
        let initialFrame = try await captureService.capture(
            window: descriptor,
            using: windowService,
            timeoutMilliseconds: frameCaptureTimeoutMilliseconds
        )
        var frames = [SequenceFrame(
            index: 0,
            capturedAt: Date(),
            frame: initialFrame,
            imageDifferenceFromPrevious: nil,
            estimatedVerticalDisplacement: nil,
            contentMatchRegion: matchRegion,
            stitchOutputRegion: stitchOutputRegion
        )]
        var scrollSteps: [ScrollStep] = []
        onFrameCaptured(frames[0])
        iphonePageScrollLog(
            diagnosticID,
            "initial frame index=0 pixels=\(initialFrame.cgImage.width)x\(initialFrame.cgImage.height)"
        )

        try await activateMirroringApplication(
            mirroringApplication,
            timing: timing,
            diagnosticID: diagnosticID
        )
        guard CGWarpMouseCursorPosition(targetPoint) == .success else {
            iphonePageScrollLog(diagnosticID, "pointer move failed target=(\(Int(targetPoint.x)),\(Int(targetPoint.y)))")
            throw MirroringScrollError.pointerMoveFailed
        }
        try await wait(milliseconds: timing.pointerSettleMilliseconds)

        var consecutiveNoMovementCount = 0
        var wheelDelta = mode.wheelDelta
        var estimatedOutputHeight = Int(CGFloat(initialFrame.cgImage.height) * stitchOutputRegion.height)
        while frames.count < effectiveMaximumFrameCount {
            try Task.checkCancellation()
            if let deadline, clock.now >= deadline {
                iphonePageScrollLog(diagnosticID, "scroll sequence time limit reached")
                return SequenceResult(
                    mode: mode,
                    frames: frames,
                    scrollSteps: scrollSteps,
                    stopReason: .captureTimeLimitReached,
                    timing: timing,
                    targetWindowBounds: descriptor.bounds,
                    targetPoint: targetPoint
                )
            }
            let nudgePoint = boundedNudge(from: targetPoint, in: descriptor.bounds)
            postMouseMoved(to: nudgePoint, deltaX: 2, deltaY: 2)
            try await wait(milliseconds: timing.pointerSettleMilliseconds)
            iphonePageScrollLog(
                diagnosticID,
                "scroll attempt=\(scrollSteps.count + 1) target=(\(Int(targetPoint.x)),\(Int(targetPoint.y))) delta=\(wheelDelta) event_requested=true"
            )
            guard postScroll(at: targetPoint, delta: wheelDelta) else {
                iphonePageScrollLog(diagnosticID, "scroll event unavailable attempt=\(scrollSteps.count + 1)")
                return SequenceResult(
                    mode: mode,
                    frames: frames,
                    scrollSteps: scrollSteps,
                    stopReason: .scrollEventUnavailable,
                    timing: timing,
                    targetWindowBounds: descriptor.bounds,
                    targetPoint: targetPoint
                )
            }
            iphonePageScrollLog(diagnosticID, "scroll event created=true posted=true attempt=\(scrollSteps.count + 1)")
            try await wait(milliseconds: timing.frameStabilizationMilliseconds)
            try Task.checkCancellation()

            let nextFrame: MirroringCaptureService.CapturedFrame
            do {
                nextFrame = try await captureService.capture(
                    window: descriptor,
                    using: windowService,
                    timeoutMilliseconds: frameCaptureTimeoutMilliseconds
                )
            } catch MirroringCaptureError.captureTimedOut {
                return SequenceResult(
                    mode: mode,
                    frames: frames,
                    scrollSteps: scrollSteps,
                    stopReason: .frameCaptureTimedOut,
                    timing: timing,
                    targetWindowBounds: descriptor.bounds,
                    targetPoint: targetPoint
                )
            }
            let difference = imageDifference(
                from: frames[frames.count - 1].frame.cgImage,
                to: nextFrame.cgImage,
                normalizedRegion: matchRegion
            )
            let pageChanged = difference > imageDifferenceThreshold
            let verticalDisplacement = estimatedVerticalDisplacement(
                from: frames[frames.count - 1].frame.cgImage,
                to: nextFrame.cgImage,
                normalizedRegion: matchRegion
            )
            let step = ScrollStep(
                attemptIndex: scrollSteps.count + 1,
                attemptedAt: Date(),
                imageDifference: difference,
                pageChanged: pageChanged,
                estimatedVerticalDisplacement: verticalDisplacement,
                targetContentDisplacementFraction: mode.targetContentDisplacementFraction
            )
            scrollSteps.append(step)
            onScrollStep(step)
            iphonePageScrollLog(
                diagnosticID,
                "scroll step attempt=\(step.attemptIndex) imageDifference=\(step.imageDifference) pageChanged=\(step.pageChanged) estimatedDisplacement=\(step.estimatedVerticalDisplacement.map(String.init) ?? "nil")"
            )

            guard pageChanged else {
                consecutiveNoMovementCount += 1
                if consecutiveNoMovementCount == 1 {
                    guard CGWarpMouseCursorPosition(targetPoint) == .success else {
                        throw MirroringScrollError.pointerMoveFailed
                    }
                    try await wait(milliseconds: timing.pointerSettleMilliseconds)
                    continue
                }
                return SequenceResult(
                    mode: mode,
                    frames: frames,
                    scrollSteps: scrollSteps,
                    stopReason: .probableBottom,
                    timing: timing,
                    targetWindowBounds: descriptor.bounds,
                    targetPoint: targetPoint
                )
            }
            consecutiveNoMovementCount = 0

            if mode == .scrollingScreenshot, verticalDisplacement == nil {
                return SequenceResult(
                    mode: mode,
                    frames: frames,
                    scrollSteps: scrollSteps,
                    stopReason: .unreliableImageOverlap,
                    timing: timing,
                    targetWindowBounds: descriptor.bounds,
                    targetPoint: targetPoint
                )
            }

            if let verticalDisplacement,
               verticalDisplacement >= Int(CGFloat(nextFrame.cgImage.height) * matchRegion.height * 0.90) {
                return SequenceResult(
                    mode: mode,
                    frames: frames,
                    scrollSteps: scrollSteps,
                    stopReason: .excessiveScrollDisplacement,
                    timing: timing,
                    targetWindowBounds: descriptor.bounds,
                    targetPoint: targetPoint
                )
            }

            if mode == .scrollingScreenshot, let verticalDisplacement {
                estimatedOutputHeight += verticalDisplacement
                if estimatedOutputHeight > scrollingScreenshotSafetyOutputHeight {
                    return SequenceResult(
                        mode: mode,
                        frames: frames,
                        scrollSteps: scrollSteps,
                        stopReason: .reachedSafetyLimit,
                        timing: timing,
                        targetWindowBounds: descriptor.bounds,
                        targetPoint: targetPoint
                    )
                }
                wheelDelta = adjustedWheelDelta(
                    current: wheelDelta,
                    measuredDisplacement: verticalDisplacement,
                    contentHeight: Int(CGFloat(nextFrame.cgImage.height) * matchRegion.height),
                    targetFraction: mode.targetContentDisplacementFraction
                )
            }

            let sequenceFrame = SequenceFrame(
                index: frames.count,
                capturedAt: Date(),
                frame: nextFrame,
                imageDifferenceFromPrevious: difference,
                estimatedVerticalDisplacement: verticalDisplacement,
                contentMatchRegion: matchRegion,
                stitchOutputRegion: stitchOutputRegion
            )
            frames.append(sequenceFrame)
            onFrameCaptured(sequenceFrame)
            iphonePageScrollLog(diagnosticID, "frame captured index=\(sequenceFrame.index) total=\(frames.count)")
        }

        return SequenceResult(
            mode: mode,
            frames: frames,
            scrollSteps: scrollSteps,
            stopReason: mode == .scrollingScreenshot ? .reachedSafetyLimit : .reachedMaximum,
            timing: timing,
            targetWindowBounds: descriptor.bounds,
            targetPoint: targetPoint
        )
    }

    private func contentPoint(in bounds: CGRect) -> CGPoint {
        let inset = min(max(min(bounds.width, bounds.height) * 0.08, 12), 36)
        return bounds.insetBy(dx: inset, dy: inset).center
    }

    private func boundedNudge(from point: CGPoint, in bounds: CGRect) -> CGPoint {
        let safeBounds = bounds.insetBy(dx: 8, dy: 8)
        return CGPoint(
            x: min(max(point.x + 2, safeBounds.minX), safeBounds.maxX),
            y: min(max(point.y + 2, safeBounds.minY), safeBounds.maxY)
        )
    }

    private func postMouseMoved(to point: CGPoint, deltaX: Int64, deltaY: Int64) {
        guard let event = CGEvent(
            mouseEventSource: nil,
            mouseType: .mouseMoved,
            mouseCursorPosition: point,
            mouseButton: .left
        ) else { return }
        event.setIntegerValueField(.mouseEventDeltaX, value: deltaX)
        event.setIntegerValueField(.mouseEventDeltaY, value: deltaY)
        event.post(tap: .cghidEventTap)
    }

    private func postScroll(at point: CGPoint, delta: Int32) -> Bool {
        guard let event = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 1,
            wheel1: delta,
            wheel2: 0,
            wheel3: 0
        ) else { return false }
        event.location = point
        event.post(tap: .cghidEventTap)
        return true
    }

    /// Cooperative activation can be denied even if an API call returns
    /// successfully. The frontmost PID is the only success condition before
    /// this service injects a scroll event.
    private func activateMirroringApplication(
        _ mirroringApplication: NSRunningApplication,
        timing: Timing,
        diagnosticID: String
    ) async throws {
        let targetPID = mirroringApplication.processIdentifier
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID {
            iphonePageScrollLog(diagnosticID, "activation already_frontmost=true")
            return
        }

        var workspaceRequestSucceeded = false
        if let bundleURL = mirroringApplication.bundleURL {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            configuration.createsNewApplicationInstance = false
            do {
                let opened = try await NSWorkspace.shared.openApplication(
                    at: bundleURL,
                    configuration: configuration
                )
                workspaceRequestSucceeded = opened.processIdentifier == targetPID
                iphonePageScrollLog(
                    diagnosticID,
                    "workspace activation requested returnedPID=\(opened.processIdentifier) matchesTarget=\(workspaceRequestSucceeded)"
                )
            } catch {
                iphonePageScrollLog(diagnosticID, "workspace activation failed error=\(error.localizedDescription)")
            }
        } else {
            iphonePageScrollLog(diagnosticID, "workspace activation unavailable reason=missing_bundle_url")
        }

        try await wait(milliseconds: timing.activationWaitMilliseconds)
        let frontmostAfterWorkspace = NSWorkspace.shared.frontmostApplication
        iphonePageScrollLog(
            diagnosticID,
            "workspace activation result=requested=\(workspaceRequestSucceeded) frontmostAfter=\(frontmostAfterWorkspace?.bundleIdentifier ?? "none") pid=\(frontmostAfterWorkspace?.processIdentifier ?? 0)"
        )
        if frontmostAfterWorkspace?.processIdentifier == targetPID {
            return
        }

        let raiseResult = raiseMirroringAccessibilityWindow(mirroringApplication)
        iphonePageScrollLog(diagnosticID, "AXRaise result=\(raiseResult)")
        try await wait(milliseconds: timing.activationWaitMilliseconds)
        let frontmostAfterRaise = NSWorkspace.shared.frontmostApplication
        iphonePageScrollLog(
            diagnosticID,
            "AXRaise frontmostAfter=\(frontmostAfterRaise?.bundleIdentifier ?? "none") pid=\(frontmostAfterRaise?.processIdentifier ?? 0)"
        )
        guard frontmostAfterRaise?.processIdentifier == targetPID else {
            throw MirroringScrollError.mirroringActivationFailed
        }
    }

    /// AXRaise is intentionally a constrained fallback. It never enumerates or
    /// acts on windows outside the known iPhone Mirroring process.
    private func raiseMirroringAccessibilityWindow(_ application: NSRunningApplication) -> String {
        guard application.bundleIdentifier == "com.apple.ScreenContinuity" else {
            return "skipped_non_mirroring_bundle"
        }
        let applicationElement = AXUIElementCreateApplication(application.processIdentifier)
        var focusedValue: CFTypeRef?
        let focusedError = AXUIElementCopyAttributeValue(
            applicationElement,
            kAXFocusedWindowAttribute as CFString,
            &focusedValue
        )
        let targetWindow: AXUIElement?
        if focusedError == .success,
           let focusedValue,
           CFGetTypeID(focusedValue) == AXUIElementGetTypeID() {
            targetWindow = unsafeBitCast(focusedValue, to: AXUIElement.self)
        } else {
            var windowsValue: CFTypeRef?
            let windowsError = AXUIElementCopyAttributeValue(
                applicationElement,
                kAXWindowsAttribute as CFString,
                &windowsValue
            )
            guard windowsError == .success,
                  let windows = windowsValue as? [AXUIElement],
                  let firstWindow = windows.first else {
                return "window_lookup_failed focused=\(focusedError.rawValue) windows=\(windowsError.rawValue)"
            }
            targetWindow = firstWindow
        }
        guard let targetWindow else { return "window_lookup_failed" }
        let result = AXUIElementPerformAction(targetWindow, kAXRaiseAction as CFString)
        return "error_code=\(result.rawValue)"
    }

    private var normalizedContentMatchRegion: CGRect {
        CGRect(x: 0.08, y: 0.12, width: 0.84, height: 0.72)
    }

    /// Retains the full horizontal page width. The top chrome is kept once from
    /// the first frame and the bottom area once from the final frame by the
    /// stitcher; only the central body is repeated across seams.
    private var normalizedStitchOutputRegion: CGRect {
        CGRect(x: 0, y: 0.06, width: 1, height: 0.88)
    }

    private func adjustedWheelDelta(
        current: Int32,
        measuredDisplacement: Int,
        contentHeight: Int,
        targetFraction: CGFloat
    ) -> Int32 {
        guard measuredDisplacement > 0, contentHeight > 0 else { return current }
        let target = Double(contentHeight) * Double(targetFraction)
        let ratio = min(max(target / Double(measuredDisplacement), 0.70), 1.45)
        let adjustedMagnitude = min(max(abs(Double(current)) * ratio, 48), 180)
        return -Int32(adjustedMagnitude.rounded())
    }

    private func wait(milliseconds: Int) async throws {
        try Task.checkCancellation()
        try await Task.sleep(for: .milliseconds(milliseconds))
        try Task.checkCancellation()
    }

    private func imageDifference(
        from before: CGImage,
        to after: CGImage,
        normalizedRegion: CGRect = .init(x: 0, y: 0, width: 1, height: 1)
    ) -> Int {
        guard before.width == after.width, before.height == after.height,
              let beforePixels = thumbnailPixels(for: before, normalizedRegion: normalizedRegion),
              let afterPixels = thumbnailPixels(for: after, normalizedRegion: normalizedRegion) else {
            return Int.max
        }
        return zip(beforePixels, afterPixels).reduce(0) { partial, pair in
            partial + abs(Int(pair.0) - Int(pair.1))
        }
    }

    /// Measures the overlap between the bottom of the prior content frame and
    /// the top of the new one. This stays image-only: it never infers movement
    /// from OCR text or scroll-event delivery alone.
    private func estimatedVerticalDisplacement(
        from before: CGImage,
        to after: CGImage,
        normalizedRegion: CGRect
    ) -> Int? {
        let width = 64
        let height = 192
        guard let beforePixels = grayscalePixels(for: before, normalizedRegion: normalizedRegion, width: width, height: height),
              let afterPixels = grayscalePixels(for: after, normalizedRegion: normalizedRegion, width: width, height: height) else {
            return nil
        }
        var candidates: [(shift: Int, score: Double)] = []
        // A non-zero lower bound rejects identical frames, not valid small
        // movements. The minimum overlap remains 22%, enough to validate a
        // seam even for the faster long-screenshot strategy.
        for shift in 2...Int(Double(height) * 0.78) {
            let overlapHeight = height - shift
            guard overlapHeight >= 36 else { continue }
            var total = 0
            for y in 0..<overlapHeight {
                for x in 0..<width {
                    total += abs(Int(beforePixels[(y + shift) * width + x]) - Int(afterPixels[y * width + x]))
                }
            }
            candidates.append((shift, Double(total) / Double(max(overlapHeight * width, 1))))
        }
        guard let best = candidates.min(by: { $0.score < $1.score }), best.score < 42 else { return nil }
        // Repeated text or textures can create several nearly equal shifts.
        // Require the winning candidate to separate from non-adjacent choices
        // before treating it as a physical page movement.
        let secondBest = candidates
            .filter { abs($0.shift - best.shift) >= 5 }
            .min(by: { $0.score < $1.score })
        guard let secondBest else { return nil }
        let confidence = (secondBest.score - best.score) / max(secondBest.score, 1)
        guard confidence >= 0.06 else { return nil }
        return Int((CGFloat(best.shift) / CGFloat(height) * CGFloat(before.height) * normalizedRegion.height).rounded())
    }

    private func grayscalePixels(
        for image: CGImage,
        normalizedRegion: CGRect,
        width: Int,
        height: Int
    ) -> [UInt8]? {
        guard let croppedImage = croppedImage(image, normalizedRegion: normalizedRegion) else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * height)
        guard let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        context.interpolationQuality = .low
        context.draw(croppedImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return pixels
    }

    private func thumbnailPixels(for image: CGImage, normalizedRegion: CGRect) -> [UInt8]? {
        let width = 32
        let height = 32
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .low
        guard let croppedImage = croppedImage(image, normalizedRegion: normalizedRegion) else { return nil }
        context.draw(croppedImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return pixels
    }

    private func croppedImage(_ image: CGImage, normalizedRegion: CGRect) -> CGImage? {
        let region = normalizedRegion.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !region.isNull, !region.isEmpty else { return nil }
        return image.cropping(to: CGRect(
            x: (CGFloat(image.width) * region.origin.x).rounded(.down),
            y: (CGFloat(image.height) * region.origin.y).rounded(.down),
            width: (CGFloat(image.width) * region.width).rounded(.down),
            height: (CGFloat(image.height) * region.height).rounded(.down)
        ))
    }
}

private extension CGRect {
    var center: CGPoint {
        CGPoint(x: midX, y: midY)
    }
}

private func iphonePageScrollLog(_ requestID: String, _ message: String) {
    NSLog("[iPhonePage][%@] %@", requestID, message)
}

#if DEBUG
private func iphoneScrollExperimentLog(_ testID: String, _ message: String) {
    NSLog("[iPhoneScrollExperiment][%@] %@", testID, message)
}

private func scrollExperimentErrorCode(_ error: Error) -> String {
    switch error {
    case MirroringScrollError.accessibilityPermissionRequired:
        "accessibility_permission_required"
    case MirroringScrollError.pointerLocationUnavailable:
        "pointer_location_unavailable"
    case MirroringScrollError.pointerMoveFailed:
        "pointer_move_failed"
    case MirroringScrollError.scrollEventCreationFailed:
        "scroll_event_creation_failed"
    case MirroringScrollError.mirroringActivationFailed:
        "mirroring_activation_failed"
    case MirroringCaptureError.screenRecordingPermissionRequired:
        "screen_recording_permission_required"
    case MirroringCaptureError.captureTimedOut:
        "frame_capture_timed_out"
    case MirroringWindowError.windowNoLongerAvailable:
        "mirroring_window_unavailable"
    default:
        "experiment_failed"
    }
}
#endif

enum MirroringScrollError: LocalizedError {
    case accessibilityPermissionRequired
    case pointerLocationUnavailable
    case pointerMoveFailed
    case scrollEventCreationFailed
    case invalidMaximumFrameCount
    case mirroringActivationFailed

    var errorDescription: String? {
        switch self {
        case .accessibilityPermissionRequired:
            "需要在“系统设置 → 隐私与安全性 → 辅助功能”中允许 JobPipeline，才能发送测试滚动事件。"
        case .pointerLocationUnavailable:
            "无法读取当前系统鼠标位置，已停止滚动测试。"
        case .pointerMoveFailed:
            "无法将系统鼠标指针移动到镜像窗口内容区域，已停止滚动测试。"
        case .scrollEventCreationFailed:
            "无法创建公开 Core Graphics 滚动事件。"
        case .invalidMaximumFrameCount:
            "连续采集的最大帧数必须至少为 1。"
        case .mirroringActivationFailed:
            "无法让 iPhone Mirroring 获得前台焦点，已停止滚动采集。"
        }
    }
}
