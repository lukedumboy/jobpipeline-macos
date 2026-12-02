import AppKit
import Combine
import SwiftUI

@MainActor
private final class MirroringCaptureController: ObservableObject {
    enum Operation: Equatable {
        case inspect
        case capture
        case captureSequence
        case ocr
        case restitch
        #if DEBUG
        case scrollExperiment
        case backgroundScrollExperiment
        #endif
    }

    enum WorkflowState: Equatable {
        case idle
        case capturing(frameCount: Int)
        case processingOCR
        case stitchingImage
        case completed
        case incomplete
        case cancelled
        case failed

        var title: String {
            switch self {
            case .idle: String(localized: "capture.workflow.ready")
            case let .capturing(frameCount): String(localized: "capture.workflow.frame", defaultValue: "Capturing · Frame \(max(frameCount, 1))…")
            case .processingOCR: String(localized: "capture.workflow.ocr")
            case .stitchingImage: String(localized: "capture.workflow.stitching")
            case .completed: String(localized: "capture.workflow.complete")
            case .incomplete: String(localized: "capture.workflow.incomplete")
            case .cancelled: String(localized: "capture.workflow.cancelled")
            case .failed: String(localized: "capture.workflow.failed")
            }
        }
    }

    @Published private(set) var state: MirroringWindowService.State = .mirroringNotRunning
    @Published private(set) var frame: MirroringCaptureService.CapturedFrame?
    @Published private(set) var message: String?
    @Published private(set) var capturedSequence: [MirroringScrollService.SequenceFrame] = []
    @Published private(set) var captureScrollSteps: [MirroringScrollService.ScrollStep] = []
    @Published private(set) var captureStopReason: MirroringScrollService.CaptureStopReason?
    @Published private(set) var completedCaptureMode: MirroringScrollService.CaptureMode?
    @Published private(set) var stitchedImage: MirroringImageStitchingService.Result?
    @Published private(set) var hasAttemptedLongImageStitch = false
    @Published private(set) var ocrDocument: MirroringOCRService.Document?
    @Published private(set) var workflowState: WorkflowState = .idle
    @Published private(set) var activeOperation: Operation?
    @Published private(set) var screenRecordingAllowed = false
    @Published private(set) var accessibilityPermission: MirroringScrollService.AccessibilityPermission = .notAuthorized
    #if DEBUG
    @Published private(set) var scrollExperimentResult: MirroringScrollService.ScrollExperimentResult?
    @Published private(set) var backgroundScrollExperimentResult: MirroringBackgroundScrollExperimentService.Result?
    #endif

    private let windowService = MirroringWindowService()
    private let captureService = MirroringCaptureService()
    private let scrollService = MirroringScrollService()
    #if DEBUG
    private let backgroundScrollExperimentService = MirroringBackgroundScrollExperimentService()
    #endif
    private let ocrService = MirroringOCRService()
    private let stitchingService = MirroringImageStitchingService()
    private let pageCaptureService = MirroringPageCaptureService.shared
    let livePreview = MirroringLivePreviewService()
    private var operationTask: Task<Void, Never>?
    private var livePreviewRequested = false
    private var livePreviewRecoveryTask: Task<Void, Never>?
    private var livePreviewStateCancellable: AnyCancellable?
    private var workspaceObserverTokens: [NSObjectProtocol] = []

    init() {
        livePreviewStateCancellable = livePreview.$state.sink { [weak self] state in
            self?.handleLivePreviewStateChange(state)
        }

        let notificationCenter = NSWorkspace.shared.notificationCenter
        let handler: @Sendable (Notification) -> Void = { [weak self] notification in
            let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard application?.bundleIdentifier == "com.apple.ScreenContinuity" else { return }
            Task { @MainActor [weak self] in
                self?.handleMirroringApplicationChange()
            }
        }
        workspaceObserverTokens = [
            notificationCenter.addObserver(
                forName: NSWorkspace.didLaunchApplicationNotification,
                object: nil,
                queue: .main,
                using: handler
            ),
            notificationCenter.addObserver(
                forName: NSWorkspace.didTerminateApplicationNotification,
                object: nil,
                queue: .main,
                using: handler
            )
        ]
    }

    deinit {
        livePreviewRecoveryTask?.cancel()
        workspaceObserverTokens.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
    }

    var canCapture: Bool {
        if case .windowAvailable = state { return activeOperation == nil }
        return false
    }

    var isWorking: Bool { activeOperation != nil }
    var isCapturingWorkflow: Bool { activeOperation == .captureSequence }

    func isPerforming(_ operation: Operation) -> Bool {
        activeOperation == operation
    }

    var statusTitle: String {
        switch state {
        case .screenRecordingPermissionRequired: String(localized: "capture.permission.screenRequired")
        case .mirroringNotRunning: String(localized: "capture.window.mirroringNotRunning")
        case .mirroringNotConnected: String(localized: "capture.window.notConnected")
        case .windowUnavailable: String(localized: "capture.window.unavailable")
        case .windowAvailable: String(localized: "capture.window.available")
        }
    }

    var statusDetail: String {
        switch state {
        case .screenRecordingPermissionRequired:
            String(localized: "capture.permission.screenInstructions")
        case .mirroringNotRunning:
            String(localized: "capture.window.openMirroring")
        case .mirroringNotConnected:
            String(localized: "capture.window.waiting")
        case let .windowUnavailable(window, reason):
            String(localized: "capture.window.inaccessible", defaultValue: "Found a mirroring window (\(window.localizedDimensions)), but ScreenCaptureKit can’t access it: \(reason)")
        case let .windowAvailable(window):
            String(localized: "capture.window.logicalSize", defaultValue: "\(window.ownerName) · Logical size: \(window.localizedDimensions) points")
        }
    }

    var statusSymbol: String {
        switch state {
        case .windowAvailable: "iphone.gen3.radiowaves.left.and.right"
        case .screenRecordingPermissionRequired, .windowUnavailable, .mirroringNotConnected: "iphone.slash"
        case .mirroringNotRunning: "iphone"
        }
    }

    func refresh(showProgress: Bool = false) {
        guard activeOperation == nil || !showProgress else { return }
        if showProgress { activeOperation = .inspect }
        refreshPermissions()
        Task { @MainActor in
            defer {
                if showProgress, activeOperation == .inspect {
                    activeOperation = nil
                }
            }
            let inspected = await windowService.inspect()
            state = inspected
            await reconcileLivePreview(with: inspected)
        }
    }

    func appDidBecomeActive() {
        livePreview.recordApplicationActivity(isActive: true)
        refresh(showProgress: false)
    }

    func appDidResignActive() {
        // Do not stop ScreenCaptureKit here: the user may now be operating
        // iPhone Mirroring in the foreground.
        livePreview.recordApplicationActivity(isActive: false)
    }

    func setLivePreviewEnabled(_ enabled: Bool) {
        livePreviewRequested = enabled
        if enabled {
            livePreview.recordApplicationActivity(isActive: NSApp.isActive)
            Task { @MainActor in
                await startLivePreviewIfPossible()
            }
        } else {
            livePreviewRecoveryTask?.cancel()
            livePreviewRecoveryTask = nil
            Task { await livePreview.stop() }
        }
    }

    func stopLivePreview() {
        livePreviewRequested = false
        livePreviewRecoveryTask?.cancel()
        livePreviewRecoveryTask = nil
        Task { await livePreview.stop() }
    }

    private func startLivePreviewIfPossible() async {
        guard livePreviewRequested, activeOperation != .captureSequence else { return }
        let inspected = await windowService.inspect()
        state = inspected
        await reconcileLivePreview(with: inspected)
    }

    private func reconcileLivePreview(with inspected: MirroringWindowService.State) async {
        guard livePreviewRequested, activeOperation != .captureSequence else { return }
        guard case let .windowAvailable(descriptor) = inspected else {
            await livePreview.setUnavailable(statusDetail)
            return
        }
        await livePreview.start(descriptor: descriptor, using: windowService)
    }

    private func handleLivePreviewStateChange(_ previewState: MirroringLivePreviewService.State) {
        guard livePreviewRequested, activeOperation != .captureSequence else { return }
        switch previewState {
        case .failed, .unavailable:
            beginLivePreviewRecoveryIfNeeded()
        case .running:
            livePreviewRecoveryTask?.cancel()
            livePreviewRecoveryTask = nil
        case .stopped, .starting, .permissionRequired:
            break
        }
    }

    private func handleMirroringApplicationChange() {
        guard livePreviewRequested else { return }
        Task { @MainActor [weak self] in
            self?.refresh(showProgress: false)
        }
    }

    private func beginLivePreviewRecoveryIfNeeded() {
        guard livePreviewRecoveryTask == nil else { return }
        livePreviewRecoveryTask = Task { [weak self] in
            defer { self?.livePreviewRecoveryTask = nil }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self,
                      self.livePreviewRequested,
                      self.activeOperation != .captureSequence else {
                    return
                }
                await self.startLivePreviewIfPossible()
                if case .running = self.livePreview.state {
                    return
                }
            }
        }
    }

    func refreshPermissions() {
        screenRecordingAllowed = CGPreflightScreenCaptureAccess()
        accessibilityPermission = scrollService.accessibilityPermission()
    }

    func requestScreenRecordingAccess() {
        _ = captureService.requestScreenRecordingAccess()
        message = String(localized: "capture.permission.screenRequested")
        refreshPermissions()
    }

    func requestAccessibilityAccess() {
        scrollService.requestAccessibilityAccess()
        message = String(localized: "capture.permission.accessibilityRequested")
        refreshPermissions()
    }

    func openAccessibilitySettings() {
        scrollService.openAccessibilitySettings()
        message = String(localized: "capture.permission.accessibilityOpened")
    }

    func capture() {
        guard case let .windowAvailable(window) = state else {
            message = String(localized: "capture.window.detectFirst")
            return
        }
        begin(.capture) {
            let captured = try await self.captureService.capture(window: window, using: self.windowService)
            self.frame = captured
            self.message = String(localized: "capture.result.frameCaptured", defaultValue: "Captured the current frame: \(captured.cgImage.width) × \(captured.cgImage.height) pixels.")
        }
    }

    func captureSequence(
        maximumFrameCount: Int,
        mode: MirroringScrollService.CaptureMode,
        timing: MirroringScrollService.Timing
    ) {
        guard case let .windowAvailable(window) = state else {
            message = String(localized: "capture.window.detectFirst")
            return
        }
        capturedSequence = []
        captureScrollSteps = []
        captureStopReason = nil
        completedCaptureMode = nil
        stitchedImage = nil
        hasAttemptedLongImageStitch = false
        ocrDocument = nil
        workflowState = .capturing(frameCount: 0)
        begin(.captureSequence) {
            await self.livePreview.stop()
            defer {
                if self.livePreviewRequested {
                    Task { @MainActor in
                        await self.startLivePreviewIfPossible()
                    }
                }
            }
            let result: MirroringScrollService.SequenceResult
            let pageCapture: MirroringPageCaptureService.Result?
            switch mode {
            case .scrollingScreenshot:
                let captured = try await self.pageCaptureService.captureCurrentPage(
                    timing: timing
                ) { sequenceFrame in
                    self.capturedSequence.append(sequenceFrame)
                    self.frame = sequenceFrame.frame
                    self.workflowState = .capturing(frameCount: self.capturedSequence.count)
                } onScrollStep: { step in
                    self.captureScrollSteps.append(step)
                }
                result = captured.sequence
                pageCapture = captured
            case .multiFrameOCR:
                result = try await self.scrollService.captureSequence(
                    descriptor: window,
                    windowService: self.windowService,
                    captureService: self.captureService,
                    maximumFrameCount: maximumFrameCount,
                    mode: mode,
                    timing: timing
                ) { sequenceFrame in
                    self.capturedSequence.append(sequenceFrame)
                    self.frame = sequenceFrame.frame
                    self.workflowState = .capturing(frameCount: self.capturedSequence.count)
                } onScrollStep: { step in
                    self.captureScrollSteps.append(step)
                }
                pageCapture = nil
            }
            self.captureStopReason = result.stopReason
            let successfulScrolls = result.scrollSteps.filter(\.pageChanged).count
            switch mode {
            case .multiFrameOCR:
                self.message = String(localized: "capture.progress.framesOCR", defaultValue: "\(result.frames.count) frames captured. Recognizing text…")
                self.workflowState = .processingOCR
                try await self.recognize(frames: result.frames)
                let outcome = result.stopReason == .probableBottom ? String(localized: "capture.result.multiFrameComplete") : String(localized: "capture.result.multiFramePartial")
                self.message = String(localized: "capture.result.multiFrameSummary", defaultValue: "\(outcome) · Frames kept: \(result.frames.count). Confirmed scrolls: \(successfulScrolls)/\(result.scrollSteps.count). \(result.stopReason.localizedDescription)")
            case .scrollingScreenshot:
                self.message = String(localized: "capture.progress.framesStitching", defaultValue: "\(result.frames.count) frames captured. Stitching long image…")
                self.workflowState = .stitchingImage
                self.hasAttemptedLongImageStitch = true
                self.stitchedImage = pageCapture?.stitchedImage
                if let quality = self.stitchedImage?.quality {
                    let outcome = quality.completeness == .probableBottom ? String(localized: "capture.result.stitchComplete") : String(localized: "capture.result.stitchPartial")
                    self.message = String(localized: "capture.result.stitchSummary", defaultValue: "\(outcome) · Reliably stitched \(quality.stitchedFrameCount)/\(quality.inputFrameCount) frames. \(quality.localizedSummary) \(result.stopReason.localizedDescription)")
                } else {
                    self.message = String(localized: "capture.result.stitchFailedWithFrames", defaultValue: "Long image stitching failed: \(pageCapture?.stitchingError ?? String(localized: "capture.error.noStitchedImage")). Original frames kept: \(result.frames.count).")
                }
            }
            self.completedCaptureMode = result.mode
            if mode == .scrollingScreenshot {
                self.workflowState = self.stitchedImage?.quality.completeness == .probableBottom ? .completed : .incomplete
            } else {
                self.workflowState = result.stopReason == .probableBottom ? .completed : .incomplete
            }
        }
    }

    func recognizeCapturedFrames() {
        guard !capturedSequence.isEmpty else {
            message = String(localized: "capture.error.noFramesForOCR")
            return
        }
        begin(.ocr) {
            try await self.recognize(frames: self.capturedSequence)
            self.message = String(localized: "capture.result.ocrComplete", defaultValue: "OCR complete · \(self.ocrDocument?.rawLines.count ?? 0) lines recognized.")
        }
    }

    /// Rebuilds only the derived long image. It never captures again or sends
    /// a scrolling event, so users can safely retry after an uncertain seam.
    func restitchCapturedFrames() {
        guard !capturedSequence.isEmpty else {
            message = String(localized: "capture.error.noFramesToRestitch")
            return
        }
        let stopReason = captureStopReason ?? .reachedSafetyLimit
        hasAttemptedLongImageStitch = true
        begin(.restitch) {
            self.workflowState = .stitchingImage
            self.stitchedImage = try self.stitchingService.stitch(
                frames: self.capturedSequence,
                stopReason: stopReason
            )
            self.completedCaptureMode = .scrollingScreenshot
            let quality = self.stitchedImage!.quality
            self.workflowState = quality.completeness == .probableBottom ? .completed : .incomplete
            self.message = String(localized: "capture.result.restitch", defaultValue: "Reliably restitched \(quality.stitchedFrameCount)/\(quality.inputFrameCount) original frames without controlling the mirroring window again.")
        }
    }

    #if DEBUG
    /// Exports untouched capture frames only after the developer chooses a
    /// destination. This is intentionally excluded from release builds.
    func exportCapturedFramesForTwoFrameReview() {
        guard !capturedSequence.isEmpty else {
            message = String(localized: "capture.error.noFramesToExport")
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = String(localized: "capture.export.title")
        panel.message = String(localized: "capture.export.chooseFolder")
        guard panel.runModal() == .OK, let parent = panel.url else { return }

        do {
            let formatter = ISO8601DateFormatter()
            let safeStamp = formatter.string(from: .now)
                .replacingOccurrences(of: ":", with: "-")
            let folder = parent.appendingPathComponent("JobPipeline-Capture-\(safeStamp)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)

            var frames: [[String: Any]] = []
            for sequenceFrame in capturedSequence {
                guard let png = NSBitmapImageRep(cgImage: sequenceFrame.frame.cgImage)
                    .representation(using: .png, properties: [:]) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                let name = String(format: "frame_%03d.png", sequenceFrame.index)
                try png.write(to: folder.appendingPathComponent(name), options: .atomic)
                frames.append([
                    "index": sequenceFrame.index,
                    "file": name,
                    "captured_at": formatter.string(from: sequenceFrame.capturedAt),
                    "width": sequenceFrame.frame.cgImage.width,
                    "height": sequenceFrame.frame.cgImage.height,
                    "estimated_vertical_displacement": sequenceFrame.estimatedVerticalDisplacement ?? NSNull()
                ])
            }
            let metadata: [String: Any] = [
                "format": "JobPipeline iPhone Capture raw frames",
                "frame_count": capturedSequence.count,
                "capture_mode": completedCaptureMode?.rawValue ?? NSNull(),
                "stop_reason": captureStopReason?.description ?? NSNull(),
                "frames": frames
            ]
            let data = try JSONSerialization.data(withJSONObject: metadata, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: folder.appendingPathComponent("metadata.json"), options: .atomic)
            message = String(localized: "capture.export.success", defaultValue: "Original PNG frames exported: \(capturedSequence.count) · \(folder.lastPathComponent).")
        } catch {
            message = String(localized: "capture.export.failure", defaultValue: "Could not export the original frames: \(error.localizedDescription)")
        }
    }
    #endif

    private func recognize(frames: [MirroringScrollService.SequenceFrame]) async throws {
        let document = try await ocrService.recognize(frames: frames)
        ocrDocument = document
    }

    func copyOCRText() {
        guard let text = ocrDocument?.text, !text.isEmpty else {
            message = String(localized: "capture.clipboard.noOCR")
            return
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard pasteboard.setString(text, forType: .string) else {
            message = String(localized: "capture.clipboard.failed")
            return
        }
        message = String(localized: "capture.clipboard.copiedOCR", defaultValue: "Copied \(ocrDocument?.retainedLines.count ?? 0) lines of OCR text.")
    }

    func cancelCaptureSequence() {
        guard activeOperation == .captureSequence else { return }
        message = String(localized: "capture.progress.cancelling")
        operationTask?.cancel()
    }

    #if DEBUG
    func runScrollExperiment(mode: MirroringScrollService.ScrollExperimentMode) {
        guard activeOperation == nil else { return }
        refreshPermissions()
        guard screenRecordingAllowed else {
            message = String(localized: "capture.permission.screenForScroll")
            return
        }
        guard accessibilityPermission.isAuthorized else {
            message = String(localized: "capture.permission.accessibilityForScroll")
            return
        }
        begin(.scrollExperiment) {
            let inspected = await self.windowService.inspect()
            self.state = inspected
            guard case let .windowAvailable(window) = inspected else {
                throw ScrollExperimentUIError.windowUnavailable(self.statusDetail)
            }
            self.message = String(localized: "capture.scroll.sending", defaultValue: "Running \(mode.localizedTitle). One scroll event will be sent.")
            let result = try await self.scrollService.runScrollExperiment(
                mode: mode,
                descriptor: window,
                windowService: self.windowService,
                captureService: self.captureService
            )
            self.scrollExperimentResult = result
            self.message = result.pageChanged
                ? String(localized: "capture.scroll.confirmed", defaultValue: "\(mode.localizedTitle) confirmed page movement (difference: \(result.imageDifference)).")
                : String(localized: "capture.scroll.unconfirmed", defaultValue: "\(mode.localizedTitle) sent a scroll event. Page movement wasn’t confirmed (difference: \(result.imageDifference)).")
        }
    }

    /// The countdown gives the user time to return to ChatGPT, Xcode, or
    /// another app. The private experiment itself refuses to run if this app
    /// or iPhone Mirroring is frontmost at the moment of event delivery.
    func runBackgroundScrollExperiment() {
        guard activeOperation == nil else { return }
        refreshPermissions()
        guard screenRecordingAllowed else {
            message = String(localized: "capture.permission.screenForBackgroundScroll")
            return
        }
        begin(.backgroundScrollExperiment) {
            for remaining in stride(from: 3, through: 1, by: -1) {
                self.message = String(localized: "capture.scroll.backgroundCountdown", defaultValue: "Background scroll starts in \(remaining) seconds. Switch to ChatGPT, Xcode, or another app outside iPhone Mirroring.")
                try await Task.sleep(for: .seconds(1))
            }
            let inspected = await self.windowService.inspect()
            self.state = inspected
            guard case let .windowAvailable(window) = inspected else {
                throw ScrollExperimentUIError.windowUnavailable(self.statusDetail)
            }
            self.message = String(localized: "capture.scroll.backgroundSending")
            let result = try await self.backgroundScrollExperimentService.run(
                descriptor: window,
                windowService: self.windowService,
                captureService: self.captureService
            )
            self.backgroundScrollExperimentResult = result
            self.message = result.pageChanged
                ? String(localized: "capture.scroll.backgroundConfirmed", defaultValue: "The background event moved the page (difference: \(result.imageDifference)).")
                : String(localized: "capture.scroll.backgroundUnconfirmed", defaultValue: "The background event was submitted. Page movement wasn’t confirmed (difference: \(result.imageDifference)).")
        }
    }
    #endif

    private func begin(_ operation: Operation, _ action: @escaping @MainActor () async throws -> Void) {
        guard activeOperation == nil else { return }
        activeOperation = operation
        message = nil
        let task = Task { @MainActor in
            defer { self.activeOperation = nil }
            do {
                try await action()
                self.refresh(showProgress: false)
            } catch is CancellationError {
                if operation == .captureSequence {
                    self.captureStopReason = .cancelled
                    self.workflowState = .cancelled
                    self.message = String(localized: "capture.result.cancelledFrames", defaultValue: "Continuous capture cancelled. Original frames kept: \(self.capturedSequence.count).")
                }
                self.refresh(showProgress: false)
            } catch {
                self.message = String(localized: "capture.error.operation", defaultValue: "Capture operation failed: \(error.localizedDescription)")
                if operation == .captureSequence {
                    self.workflowState = .failed
                }
                self.refresh(showProgress: false)
            }
            self.operationTask = nil
        }
        operationTask = task
    }
}

#if DEBUG
private enum ScrollExperimentUIError: LocalizedError {
    case windowUnavailable(String)

    var errorDescription: String? {
        switch self {
        case let .windowUnavailable(message): message
        }
    }
}
#endif

#if false
// Obsolete Phase 1 verification UI. It is excluded while retained only as a
// short-lived source reference during the ongoing uncommitted Capture work.
private struct LegacyIPhoneCaptureView: View {
    private enum PreviewMode: String, CaseIterable, Identifiable {
        case fit = "适应"
        case actual = "100%"
        var id: Self { self }
    }

    private enum PreviewContentMode: String, CaseIterable, Identifiable {
        case frames = "截图"
        case text = "OCR 文本"

        var id: Self { self }
    }

    private enum CaptureTimingPreset: String, CaseIterable, Identifiable {
        case standard = "标准"
        case cautious = "慢速"

        var id: Self { self }

        var timing: MirroringScrollService.Timing {
            switch self {
            case .standard: .standard
            case .cautious: .cautious
            }
        }
    }

    @StateObject private var controller = MirroringCaptureController()
    @State private var previewMode: PreviewMode = .fit
    @State private var zoom: Double = 1
    @State private var scrollTestMode: MirroringScrollService.ScrollTestMode = .activationOnly
    @State private var maximumFrameCount = 12
    @State private var captureTimingPreset: CaptureTimingPreset = .standard
    @State private var selectedSequenceFrameIndex = 0
    @State private var previewContentMode: PreviewContentMode = .frames

    var body: some View {
        GeometryReader { proxy in
            HStack(alignment: .top, spacing: 20) {
                controlPane
                    .frame(width: min(max(proxy.size.width * 0.34, 290), 360))
                Divider()
                previewPane
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .navigationTitle(ProjectPage.iPhoneCapture.title)
        .task { controller.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            controller.appDidBecomeActive()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            controller.appDidResignActive()
        }
        .onChange(of: controller.capturedSequence.count) { _, count in
            if count > 0 {
                selectedSequenceFrameIndex = count - 1
            }
        }
    }

    private var controlPane: some View {
        VStack(alignment: .leading, spacing: 16) {
            statusSection
            actionsSection
            resultSection
            permissionsSection
            Spacer(minLength: 0)
        }
        .frame(maxHeight: .infinity, alignment: .topLeading)
    }

    private var statusSection: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: controller.statusSymbol)
                .font(.title2)
                .foregroundStyle(statusColor)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 3) {
                Text("iPhone Capture")
                    .font(.title2.weight(.semibold))
                Text(controller.statusTitle)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(statusColor)
                Text(controller.statusDetail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var actionsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(action: controller.capture) {
                actionLabel(
                    operation: .capture,
                    idleTitle: "截取当前画面",
                    activeTitle: "正在截图…",
                    systemImage: "camera"
                )
            }
                .buttonStyle(.borderedProminent)
                .disabled(!controller.canCapture)
            Divider().padding(.vertical, 2)
            HStack {
                Text("连续采集").font(.headline)
                Spacer()
                Stepper("最多 \(maximumFrameCount) 帧", value: $maximumFrameCount, in: 2...30)
                    .font(.caption)
                    .disabled(controller.isWorking)
            }
            Picker("采集节奏", selection: $captureTimingPreset) {
                ForEach(CaptureTimingPreset.allCases) { preset in
                    Text(preset.rawValue).tag(preset)
                }
            }
            .pickerStyle(.segmented)
            .disabled(controller.isWorking)
            if controller.isPerforming(.captureSequence) {
                Button("取消连续采集", systemImage: "xmark.circle", action: controller.cancelCaptureSequence)
                    .buttonStyle(.bordered)
            } else {
                Button(action: {
                    controller.captureSequence(
                        maximumFrameCount: maximumFrameCount,
                        timing: captureTimingPreset.timing
                    )
                }) {
                    Label("连续采集正文（C 模式）", systemImage: "rectangle.stack.badge.plus")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!controller.canCapture || controller.isWorking)
            }
            if !controller.capturedSequence.isEmpty {
                Button(action: controller.recognizeCapturedFrames) {
                    actionLabel(
                        operation: .ocr,
                        idleTitle: "对已采集帧进行 OCR",
                        activeTitle: "正在识别文字…",
                        systemImage: "text.viewfinder"
                    )
                }
                .disabled(controller.isWorking)
            }
            Divider().padding(.vertical, 2)
            Text("单次滚动诊断").font(.headline)
            Picker("滚动测试", selection: $scrollTestMode) {
                ForEach(MirroringScrollService.ScrollTestMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .help(scrollTestMode.summary)
            .disabled(controller.isWorking)
            Button(action: { controller.scrollAndVerify(mode: scrollTestMode) }) {
                actionLabel(
                    operation: .scroll,
                    idleTitle: "测试向下滚动（\(scrollTestMode.title)）",
                    activeTitle: "正在滚动并验证…",
                    systemImage: "arrow.down.to.line.compact"
                )
            }
                .disabled(!controller.canCapture || controller.isWorking)
            Button(action: { controller.refresh(showProgress: true) }) {
                actionLabel(
                    operation: .inspect,
                    idleTitle: "重新检测",
                    activeTitle: "正在检测…",
                    systemImage: "arrow.clockwise"
                )
            }
                .disabled(controller.isWorking)
        }
    }

    @ViewBuilder
    private func actionLabel(
        operation: MirroringCaptureController.Operation,
        idleTitle: String,
        activeTitle: String,
        systemImage: String
    ) -> some View {
        if controller.isPerforming(operation) {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(activeTitle)
            }
        } else {
            Label(idleTitle, systemImage: systemImage)
        }
    }

    private var permissionsSection: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("权限").font(.headline)
            permissionRow("屏幕录制", detail: controller.screenRecordingAllowed ? "已允许" : "未授权", allowed: controller.screenRecordingAllowed) {
                controller.requestScreenRecordingAccess()
            }
            permissionRow("辅助功能", detail: controller.accessibilityPermission.description, allowed: controller.accessibilityPermission.isAuthorized) {
                controller.requestAccessibilityAccess()
            }
            if !controller.accessibilityPermission.isAuthorized {
                Button("打开辅助功能设置…", systemImage: "gearshape") { controller.openAccessibilitySettings() }
                    .font(.caption)
            }
            Text(controller.accessibilityDiagnostic)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
    }

    private func permissionRow(_ title: String, detail: String, allowed: Bool, request: @escaping () -> Void) -> some View {
        HStack(spacing: 6) {
            Image(systemName: allowed ? "checkmark.circle.fill" : "exclamationmark.circle")
                .foregroundStyle(allowed ? .green : .orange)
            Text(title).font(.caption.weight(.medium))
            Text(detail).font(.caption).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            if !allowed { Button("请求授权", action: request).font(.caption) }
        }
    }

    @ViewBuilder
    private var resultSection: some View {
        if let message = controller.message {
            VStack(alignment: .leading, spacing: 5) {
                Text("最近结果").font(.headline)
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
            if let diagnostic = controller.scrollDiagnostic {
                Text(diagnostic.details)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            }
            if !controller.capturedSequence.isEmpty {
                let confirmedMoves = controller.captureScrollSteps.filter(\.pageChanged).count
                Text("连续采集：\(controller.capturedSequence.count) 帧 · 确认滚动 \(confirmedMoves)/\(controller.captureScrollSteps.count) 次 · 原始图像保留在内存中 · 正文匹配区域已记录")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let document = controller.ocrDocument {
                Text("OCR：\(document.status.description) · 原始 \(document.rawLines.count) 行 · 去除重叠 \(document.duplicateLineCount) 行")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var previewPane: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(previewContentMode == .frames ? "截图预览" : "OCR 文本").font(.headline)
                    if let frame = displayedFrame {
                        Text("\(Int(frame.logicalSize.width)) × \(Int(frame.logicalSize.height)) pt · \(frame.cgImage.width) × \(frame.cgImage.height) px · scale \(frame.pointPixelScale, specifier: "%.2f")")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if let sequenceFrame = selectedSequenceFrame {
                            Text(sequenceFrame.imageDifferenceFromPrevious.map { "相邻帧正文差异：\($0)" } ?? "初始帧")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text("后续长截图将在此区域显示。").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Picker("预览内容", selection: $previewContentMode) {
                    ForEach(PreviewContentMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 130)
                if previewContentMode == .frames, !controller.capturedSequence.isEmpty {
                    Picker("采集帧", selection: $selectedSequenceFrameIndex) {
                        ForEach(controller.capturedSequence) { sequenceFrame in
                            Text("帧 \(sequenceFrame.index + 1)").tag(sequenceFrame.index)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 90)
                }
                if previewContentMode == .frames {
                    Picker("预览大小", selection: $previewMode) {
                    ForEach(PreviewMode.allCases) { mode in Text(mode.rawValue).tag(mode) }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 130)
                }
            }
            if previewContentMode == .frames, previewMode == .actual, displayedFrame != nil {
                HStack(spacing: 8) {
                    Text("缩放").font(.caption).foregroundStyle(.secondary)
                    Slider(value: $zoom, in: 1...3, step: 0.25)
                    Text("\(zoom, specifier: "%.2f")×")
                        .font(.caption.monospacedDigit())
                        .frame(width: 38, alignment: .trailing)
                }
            }
            previewContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private var previewContent: some View {
        if previewContentMode == .text {
            ocrPreview
        } else if let frame = displayedFrame {
            if previewMode == .fit {
                GeometryReader { proxy in
                    Image(nsImage: frame.image)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: proxy.size.width, height: proxy.size.height)
                }
                .clipShape(RoundedRectangle(cornerRadius: 12))
            } else {
                ScrollView([.horizontal, .vertical]) {
                    Image(nsImage: frame.image)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: frame.logicalSize.width * zoom, height: frame.logicalSize.height * zoom)
                        .padding(16)
                }
                .clipShape(RoundedRectangle(cornerRadius: 12))
            }
        } else {
            ContentUnavailableView(
                "尚未截取画面",
                systemImage: "camera.viewfinder",
                description: Text("检测到镜像窗口后，截取一帧以验证 ScreenCaptureKit 是否可用。")
            )
        }
    }

    @ViewBuilder
    private var ocrPreview: some View {
        if let document = controller.ocrDocument {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(document.status.description)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("复制文本", systemImage: "doc.on.doc", action: controller.copyOCRText)
                        .font(.caption)
                }
                if !document.warnings.isEmpty {
                    Text(document.warnings.joined(separator: "\n"))
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ScrollView {
                    Text(document.text)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.bottom, 12)
                }
                .font(.body)
            }
            .padding(14)
        } else {
            ContentUnavailableView(
                "尚未完成 OCR",
                systemImage: "text.viewfinder",
                description: Text("完成连续采集后会自动识别；也可以对保留的原始帧重新识别。")
            )
        }
    }

    private var displayedFrame: MirroringCaptureService.CapturedFrame? {
        if let sequenceFrame = selectedSequenceFrame {
            return sequenceFrame.frame
        }
        return controller.frame
    }

    private var selectedSequenceFrame: MirroringScrollService.SequenceFrame? {
        controller.capturedSequence.first(where: { $0.index == selectedSequenceFrameIndex })
    }

    private var statusColor: Color {
        switch controller.state {
        case .windowAvailable: .green
        case .screenRecordingPermissionRequired, .windowUnavailable, .mirroringNotConnected: .orange
        case .mirroringNotRunning: .secondary
        }
    }
}

#endif

/// The preview service is owned by MirroringCaptureController. This view only
/// observes it directly so each published frame can invalidate the preview
/// without forwarding high-frequency updates through the controller.
private struct LivePreviewPane: View {
    @ObservedObject var service: MirroringLivePreviewService
    let isCapturing: Bool

    var body: some View {
        Group {
            if let image = service.image {
                GeometryReader { proxy in
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: proxy.size.width, height: proxy.size.height)
                }
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(alignment: .bottomLeading) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(service.state.localizedTitle)
                        if let timestamp = service.lastFrameAt {
                            Text(String(localized: "capture.preview.latestFrameAt", defaultValue: "Latest frame at \(timestamp.formatted(date: .omitted, time: .standard))"))
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(8)
                }
            } else {
                ContentUnavailableView(
                    emptyTitle,
                    systemImage: symbol,
                    description: Text(detail)
                )
            }
        }
    }

    private var symbol: String {
        switch service.state {
        case .running, .starting: "iphone.gen3.radiowaves.left.and.right"
        case .stopped: "iphone"
        case .permissionRequired, .unavailable, .failed: "iphone.slash"
        }
    }

    private var emptyTitle: String {
        guard case .stopped = service.state else { return service.state.localizedTitle }
        return isCapturing
            ? String(localized: "capture.live.paused")
            : String(localized: "capture.live.checkingWindow")
    }

    private var detail: String {
        switch service.state {
        case .stopped:
            isCapturing
                ? String(localized: "capture.preview.pausedForCapture")
                : String(localized: "capture.preview.checkingWindow")
        case .starting:
            String(localized: "capture.preview.connectingVideo")
        case .running:
            String(localized: "capture.preview.waitingForFrame")
        case .permissionRequired:
            String(localized: "capture.preview.grantScreenAndReturn")
        case let .unavailable(message), let .failed(message):
            message
        }
    }
}

/// Daily-use iPhone Capture workspace.
struct iPhoneCaptureView: View {
    private enum PreviewMode: String, CaseIterable, Identifiable {
        case fit = "适应窗口"
        case actual = "100%"
        var id: Self { self }
        var title: String {
            switch self {
            case .fit: String(localized: "capture.preview.fitWindow")
            case .actual: 1.0.formatted(.percent)
            }
        }
    }

    private enum PreviewContentMode: String, CaseIterable, Identifiable {
        case live = "实时画面"
        case stitched = "长图"
        case frames = "截图"
        case text = "OCR 文本"
        var id: Self { self }
        var title: String {
            switch self {
            case .live: String(localized: "capture.preview.live")
            case .stitched: String(localized: "capture.preview.longImage")
            case .frames: String(localized: "capture.preview.frames")
            case .text: String(localized: "capture.preview.ocr")
            }
        }
    }

    private enum CaptureTimingPreset: String, CaseIterable, Identifiable {
        case standard = "标准"
        case cautious = "慢速"
        var id: Self { self }
        var title: String {
            switch self {
            case .standard: String(localized: "capture.timing.standard")
            case .cautious: String(localized: "capture.timing.cautious")
            }
        }
        var timing: MirroringScrollService.Timing {
            switch self {
            case .standard: .standard
            case .cautious: .cautious
            }
        }
    }

    @StateObject private var controller = MirroringCaptureController()
    @AppStorage("iPhoneCapture.showAdvanced") private var showsAdvanced = false
    @State private var previewMode: PreviewMode = .fit
    @State private var zoom: Double = 1
    @State private var maximumFrameCount = 12
    @State private var captureTimingPreset: CaptureTimingPreset = .standard
    @State private var captureMode: MirroringScrollService.CaptureMode = .multiFrameOCR
    @State private var selectedSequenceFrameIndex = 0
    @State private var previewContentMode: PreviewContentMode = .live
    @State private var showsOCRWarnings = false
    #if DEBUG
    @State private var scrollExperimentMode: MirroringScrollService.ScrollExperimentMode = .scrollOnly
    #endif

    var body: some View {
        GeometryReader { proxy in
            let availableWidth = proxy.size.width
            let controlsWidth = min(max(availableWidth * 0.38, 280), 400, availableWidth * 0.53)
            // Keep the same line width before and after an inset scroller appears.
            let scrollerWidth = NSScroller.preferredScrollerStyle == .legacy
                ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
                : 0
            let contentWidth = max(0, controlsWidth - 40 - scrollerWidth)

            HStack(spacing: 0) {
                ScrollView {
                    controlPane
                        .frame(width: contentWidth, alignment: .leading)
                        .padding(20)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentMargins(.horizontal, 0, for: .scrollContent)
                .frame(width: controlsWidth)

                Divider()

                previewPane
                    .padding(20)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle(ProjectPage.iPhoneCapture.title)
        .focusedSceneValue(\.iPhoneCapturePreviewZoomActions, focusedPreviewZoomActions)
        .task {
            controller.refresh()
            controller.setLivePreviewEnabled(previewContentMode == .live)
        }
        .onDisappear { controller.stopLivePreview() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            controller.appDidBecomeActive()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            controller.appDidResignActive()
        }
        .onChange(of: controller.capturedSequence.count) { _, count in
            if count > 0 { selectedSequenceFrameIndex = count - 1 }
        }
        .onChange(of: controller.ocrDocument?.text) { _, text in
            if text?.isEmpty == false { previewContentMode = .text }
        }
        .onChange(of: controller.completedCaptureMode) { _, mode in
            if mode == .scrollingScreenshot, controller.stitchedImage != nil {
                previewContentMode = .stitched
            }
        }
        .onChange(of: previewContentMode) { _, mode in
            controller.setLivePreviewEnabled(mode == .live)
        }
    }

    private var focusedPreviewZoomActions: IPhoneCapturePreviewZoomActions? {
        guard previewContentMode == .stitched || previewContentMode == .frames else { return nil }
        let mode = $previewMode
        return IPhoneCapturePreviewZoomActions(
            showActualSize: { mode.wrappedValue = .actual },
            fitToWindow: { mode.wrappedValue = .fit }
        )
    }

    private var controlPane: some View {
        VStack(alignment: .leading, spacing: 20) {
            captureActions
            latestResult
            advancedControls
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var captureActions: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(controller.statusTitle, systemImage: controller.statusSymbol)
                .font(.callout.weight(.medium))
                .foregroundStyle(statusColor)
            Text(controller.statusDetail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if controller.isCapturingWorkflow {
                Button(action: {}) {
                    capturePrimaryLabel
                }
                .buttonStyle(.borderedProminent)
                .disabled(true)
                Button("capture.continuous.cancelFullPage", systemImage: "xmark.circle", action: controller.cancelCaptureSequence)
                    .buttonStyle(.bordered)
                    .frame(maxWidth: .infinity)
            } else {
                Button(action: {
                    controller.captureSequence(
                        maximumFrameCount: maximumFrameCount,
                        mode: captureMode,
                        timing: captureTimingPreset.timing
                    )
                }) {
                    capturePrimaryLabel
                }
                .buttonStyle(.borderedProminent)
                .disabled(!controller.canCapture || controller.isWorking)
            }

            Button(action: controller.capture) {
                operationLabel(
                    operation: .capture,
                    idleTitle: String(localized: "capture.action.captureFrame"),
                    activeTitle: String(localized: "capture.progress.singleFrame"),
                    systemImage: "camera"
                )
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(!controller.canCapture || controller.isWorking)

            if !controller.screenRecordingAllowed || !controller.accessibilityPermission.isAuthorized {
                permissionHelp
            }
        }
    }

    private var permissionHelp: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !controller.screenRecordingAllowed {
                Label("capture.permission.screenForCapture", systemImage: "rectangle.on.rectangle.slash")
                    .font(.caption)
                    .foregroundStyle(.orange)
                Button("capture.permission.requestScreen", action: controller.requestScreenRecordingAccess)
                    .controlSize(.small)
            }
            if !controller.accessibilityPermission.isAuthorized {
                Label("capture.permission.accessibilityForCapture", systemImage: "hand.raised.slash")
                    .font(.caption)
                    .foregroundStyle(.orange)
                HStack(spacing: 8) {
                    Button("capture.permission.requestAccessibility", action: controller.requestAccessibilityAccess)
                    Button("capture.permission.openSettings", action: controller.openAccessibilitySettings)
                }
                .controlSize(.small)
            }
        }
        .padding(.top, 2)
    }

    @ViewBuilder
    private var capturePrimaryLabel: some View {
        if controller.isPerforming(.ocr) || controller.workflowState == .processingOCR {
            HStack(spacing: 7) {
                ProgressView().controlSize(.small)
                Text("capture.workflow.ocr")
            }
            .frame(maxWidth: .infinity)
        } else if controller.workflowState == .stitchingImage {
            HStack(spacing: 7) {
                ProgressView().controlSize(.small)
                Text("capture.workflow.stitching")
            }
            .frame(maxWidth: .infinity)
        } else if case let .capturing(frameCount) = controller.workflowState {
            HStack(spacing: 7) {
                ProgressView().controlSize(.small)
                Text(String(localized: "capture.workflow.frame", defaultValue: "Capturing · Frame \(max(frameCount, 1))…"))
            }
            .frame(maxWidth: .infinity)
        } else {
            Label(captureMode.localizedButtonTitle, systemImage: "rectangle.stack.badge.plus")
                .frame(maxWidth: .infinity)
        }
    }

    private var latestResult: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("capture.result.latestCapture").font(.headline)
            if controller.capturedSequence.isEmpty {
                Text("capture.result.noFullPage")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                resultRow(String(localized: "field.status"), controller.workflowState.title)
                resultRow(String(localized: "capture.result.mode"), controller.completedCaptureMode?.localizedTitle ?? String(localized: "capture.result.notRecorded"))
                resultRow(String(localized: "capture.result.originalFrames"), controller.capturedSequence.count.formatted())
                if controller.completedCaptureMode == .multiFrameOCR {
                    resultRow(String(localized: "capture.result.ocrLines"), (controller.ocrDocument?.retainedLines.count ?? 0).formatted())
                } else if let image = controller.stitchedImage {
                    resultRow(String(localized: "capture.result.imageSize"), String(localized: "capture.format.pixels", defaultValue: "\(image.cgImage.width) × \(image.cgImage.height) px"))
                    resultRow(String(localized: "capture.result.seams"), String(localized: "capture.result.seamCounts", defaultValue: "\(image.quality.seams.count) total · \(image.quality.untrustedSeamCount) untrusted"))
                    resultRow(String(localized: "capture.result.displacement"), image.quality.seams.map { String(localized: "capture.format.displacement", defaultValue: "\($0.verticalDisplacement) px") }.formatted(.list(type: .and)))
                    resultRow(String(localized: "capture.result.fixedRegions"), image.quality.excludedFixedRegions.map { $0.kind.localizedTitle }.formatted(.list(type: .and)))
                    resultRow(String(localized: "capture.result.stitchQuality"), image.quality.localizedSummary)
                    if let unconfirmed = image.quality.unconfirmedFrames.first {
                        Label(
                            String(localized: "capture.result.unconfirmedFrame", defaultValue: "Frame \(unconfirmed.frameIndex + 1) unconfirmed: \(unconfirmed.reason)"),
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    Button("capture.action.restitch", systemImage: "arrow.triangle.2.circlepath", action: controller.restitchCapturedFrames)
                        .controlSize(.small)
                        .disabled(controller.isWorking)
                }
                resultRow(String(localized: "capture.result.stopReason"), controller.captureStopReason?.localizedDescription ?? String(localized: "capture.result.notRecorded"))
                if let incompleteWarning {
                    Label(incompleteWarning, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                if let document = controller.ocrDocument, !document.text.isEmpty {
                    Button("capture.action.copyOCR", systemImage: "doc.on.doc", action: controller.copyOCRText)
                        .controlSize(.small)
                }
            }
            if let message = controller.message {
                Text(message)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 9))
    }

    private func resultRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Spacer(minLength: 12)
            Text(value).font(.caption).multilineTextAlignment(.trailing)
        }
    }

    private var advancedControls: some View {
        DisclosureGroup("capture.settings.title", isExpanded: $showsAdvanced) {
            VStack(alignment: .leading, spacing: 12) {
                Picker("capture.settings.mode", selection: $captureMode) {
                    ForEach(MirroringScrollService.CaptureMode.allCases) { mode in
                        Text(mode.localizedTitle).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize(horizontal: false, vertical: true)
                .disabled(controller.isWorking)

                Text(captureMode == .multiFrameOCR
                     ? String(localized: "capture.settings.ocrHelp")
                     : String(localized: "capture.settings.stitchHelp"))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Picker("capture.settings.speed", selection: $captureTimingPreset) {
                    ForEach(CaptureTimingPreset.allCases) { preset in
                        Text(preset.title).tag(preset)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(controller.isWorking)

                if captureMode == .multiFrameOCR {
                    Stepper(String(localized: "capture.settings.maximumFrames", defaultValue: "Maximum Frames: \(maximumFrameCount)"), value: $maximumFrameCount, in: 2...30)
                        .disabled(controller.isWorking)
                } else {
                    Text("capture.settings.autoScrollLimit")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                #if DEBUG
                Divider()
                Button("capture.export.reviewFrames", systemImage: "square.and.arrow.up") {
                    controller.exportCapturedFramesForTwoFrameReview()
                }
                .disabled(controller.capturedSequence.isEmpty || controller.isWorking)
                Text("capture.export.debugHelp")
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                Divider()
                Text("capture.scroll.pointerExperiment")
                    .font(.headline)
                Text("capture.scroll.pointerExperimentHelp")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("capture.scroll.experimentMode", selection: $scrollExperimentMode) {
                    ForEach(MirroringScrollService.ScrollExperimentMode.allCases) { mode in
                        Text(mode.localizedTitle).tag(mode)
                    }
                }
                .pickerStyle(.menu)
                .disabled(controller.isWorking)
                Button("capture.scroll.runSingleStep", systemImage: "cursorarrow.motionlines") {
                    controller.runScrollExperiment(mode: scrollExperimentMode)
                }
                .disabled(!controller.canCapture || controller.isWorking)
                if let result = controller.scrollExperimentResult {
                    scrollExperimentSummary(result)
                }

                Divider()
                Text("capture.scroll.backgroundExperiment")
                    .font(.headline)
                Text("capture.scroll.backgroundExperimentHelp")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("capture.scroll.startBackgroundExperiment", systemImage: "rectangle.on.rectangle") {
                    controller.runBackgroundScrollExperiment()
                }
                .disabled(!controller.canCapture || controller.isWorking)
                if let result = controller.backgroundScrollExperimentResult {
                    backgroundScrollExperimentSummary(result)
                }
                #endif
            }
            .padding(.top, 10)
        }
        .font(.callout)
    }

    #if DEBUG
    private func scrollExperimentSummary(
        _ result: MirroringScrollService.ScrollExperimentResult
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(String(localized: "capture.scroll.latestExperiment", defaultValue: "Latest experiment: \(result.mode.localizedTitle)"))
                .font(.caption.weight(.medium))
            Text(result.pageChanged ? String(localized: "capture.scroll.movementConfirmed") : String(localized: "capture.scroll.movementUnconfirmed"))
                .font(.caption)
                .foregroundStyle(result.pageChanged ? .green : .orange)
            Text(String(localized: "capture.scroll.metrics", defaultValue: "Difference: \(result.imageDifference) · Displacement: \(result.estimatedVerticalDisplacement.map { String(localized: "capture.format.displacement", defaultValue: "\($0) px") } ?? String(localized: "capture.scroll.notConfirmed")) · \(result.elapsedMilliseconds) ms"))
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(String(localized: "capture.scroll.pointerAndFrontmost", defaultValue: "Pointer \(pointDescription(result.pointerBefore)) → \(pointDescription(result.pointerAfter)) · Frontmost \(result.frontmostBefore) → \(result.frontmostAfter)"))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .padding(.top, 2)
    }

    private func pointDescription(_ point: CGPoint) -> String {
        "(\(Int(point.x)), \(Int(point.y)))"
    }

    private func backgroundScrollExperimentSummary(
        _ result: MirroringBackgroundScrollExperimentService.Result
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(result.pageChanged ? String(localized: "capture.scroll.backgroundMovementConfirmed") : String(localized: "capture.scroll.backgroundMovementUnconfirmed"))
                .font(.caption.weight(.medium))
                .foregroundStyle(result.pageChanged ? .green : .orange)
            Text(String(localized: "capture.scroll.windowServerMetrics", defaultValue: "WindowServer status: \(result.eventStatus) · Difference: \(result.imageDifference) · Displacement: \(result.estimatedVerticalDisplacement.map { String(localized: "capture.format.displacement", defaultValue: "\($0) px") } ?? String(localized: "capture.scroll.notConfirmed"))"))
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(String(localized: "capture.scroll.frontmostAndPointer", defaultValue: "Frontmost \(result.frontmostBefore) → \(result.frontmostAfter) · Pointer \(pointDescription(result.pointerBefore)) → \(pointDescription(result.pointerAfter))"))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .padding(.top, 2)
    }
    #endif

    @ViewBuilder
    private func operationLabel(
        operation: MirroringCaptureController.Operation,
        idleTitle: String,
        activeTitle: String,
        systemImage: String
    ) -> some View {
        if controller.isPerforming(operation) {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(activeTitle)
            }
        } else {
            Label(idleTitle, systemImage: systemImage)
        }
    }

    private var previewPane: some View {
        VStack(spacing: 0) {
            previewToolbar
            Divider()
            previewContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
                .padding(.top, 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var previewToolbar: some View {
        ViewThatFits(in: .horizontal) {
            previewToolbarRow(pickerStyle: .segmented)
            previewToolbarRow(pickerStyle: .menu)
        }
        .frame(height: 32)
        .padding(.bottom, 10)
    }

    private var previewTitle: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Text(previewHeading)
                .font(.headline)
            if let detail = previewDetail {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .lineLimit(1)
        .layoutPriority(1)
    }

    private var previewDetail: String? {
        if previewContentMode == .frames, let frame = displayedFrame {
            return String(localized: "capture.format.pixels", defaultValue: "\(frame.cgImage.width) × \(frame.cgImage.height) px")
        }
        if previewContentMode == .stitched, let image = controller.stitchedImage {
            return String(localized: "capture.preview.stitchedDimensions", defaultValue: "\(image.cgImage.width) × \(image.cgImage.height) px · Text Region")
        }
        if previewContentMode == .text, let document = controller.ocrDocument {
            return String(localized: "capture.preview.ocrLineCount", defaultValue: "\(document.retainedLines.count) lines · \(document.status.localizedDescription)")
        }
        return nil
    }

    private func previewToolbarRow(pickerStyle: PickerStyleChoice) -> some View {
        HStack(spacing: 10) {
            previewTitle
            Spacer(minLength: 4)
            previewAccessoryTools
                .layoutPriority(2)
            previewContentPicker(style: pickerStyle)
                .layoutPriority(2)
        }
    }

    @ViewBuilder
    private func previewContentPicker(style: PickerStyleChoice) -> some View {
        if style == .segmented {
            Picker("capture.preview.content", selection: $previewContentMode) {
                ForEach(PreviewContentMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(minWidth: 210)
        } else {
            Picker("capture.preview.content", selection: $previewContentMode) {
                ForEach(PreviewContentMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
        }
    }

    private enum PickerStyleChoice { case segmented, menu }

    @ViewBuilder
    private var previewAccessoryTools: some View {
        HStack(spacing: 8) {
            if previewContentMode == .frames {
                if controller.capturedSequence.count > 1 {
                    Picker("capture.preview.capturedFrame", selection: $selectedSequenceFrameIndex) {
                        ForEach(controller.capturedSequence) { frame in
                            Text(String(localized: "capture.preview.frameNumber", defaultValue: "Frame \(frame.index + 1)")).tag(frame.index)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(width: 82)
                }
                previewZoomMenu
            } else if previewContentMode == .stitched {
                previewZoomMenu
            } else if previewContentMode == .text, let document = controller.ocrDocument {
                Text(String(localized: "capture.preview.overlapCount", defaultValue: "\(document.duplicateLineCount) overlapping lines"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("capture.action.copyText", systemImage: "doc.on.doc", action: controller.copyOCRText)
                    .controlSize(.small)
            }
        }
    }

    private var previewZoomMenu: some View {
        Menu {
            Button {
                previewMode = .actual
            } label: {
                Label(1.0.formatted(.percent), systemImage: previewMode == .actual ? "checkmark" : "1.circle")
            }

            Button {
                previewMode = .fit
            } label: {
                Label("capture.preview.fitWindow", systemImage: previewMode == .fit ? "checkmark" : "arrow.down.right.and.arrow.up.left")
            }
        } label: {
            Label(previewMode.title, systemImage: "magnifyingglass")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    @ViewBuilder
    private var previewContent: some View {
        if previewContentMode == .live {
            LivePreviewPane(service: controller.livePreview, isCapturing: controller.isCapturingWorkflow)
        } else if previewContentMode == .text {
            ocrPreview
        } else if previewContentMode == .stitched, let stitched = controller.stitchedImage {
            stitchedPreview(stitched)
        } else if previewContentMode == .stitched {
            stitchedEmptyState
        } else if let frame = displayedFrame {
            if previewMode == .fit {
                GeometryReader { proxy in
                    Image(nsImage: frame.image)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: proxy.size.width, height: proxy.size.height)
                }
                .clipShape(RoundedRectangle(cornerRadius: 10))
            } else {
                ScrollView([.horizontal, .vertical]) {
                    Image(nsImage: frame.image)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: frame.logicalSize.width * zoom, height: frame.logicalSize.height * zoom)
                        .padding(16)
                }
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
        } else {
            ContentUnavailableView(
                String(localized: "capture.preview.noFrame"),
                systemImage: "camera.viewfinder",
                description: Text("capture.preview.fullPageOrFrameHelp")
            )
        }
    }

    @ViewBuilder
    private var stitchedEmptyState: some View {
        switch controller.workflowState {
        case .capturing:
            ContentUnavailableView(
                String(localized: "capture.preview.capturingLongImage"),
                systemImage: "camera.viewfinder",
                description: Text("capture.preview.capturingLongImageHelp")
            )
        case .stitchingImage:
            ContentUnavailableView(
                String(localized: "capture.preview.stitchingLongImage"),
                systemImage: "rectangle.on.rectangle",
                description: Text("capture.preview.stitchingHelp")
            )
        case .failed where controller.hasAttemptedLongImageStitch:
            VStack(spacing: 12) {
                ContentUnavailableView(
                    String(localized: "capture.preview.stitchFailed"),
                    systemImage: "rectangle.on.rectangle.slash",
                    description: Text(controller.message ?? String(localized: "capture.preview.stitchFailedHelp"))
                )
                if !controller.capturedSequence.isEmpty {
                    Button("capture.preview.openOriginalFrames", systemImage: "photo.on.rectangle") {
                        previewContentMode = .frames
                    }
                    .buttonStyle(.bordered)
                }
            }
        case .cancelled where !controller.capturedSequence.isEmpty,
             .incomplete where !controller.capturedSequence.isEmpty:
            VStack(spacing: 12) {
                ContentUnavailableView(
                    String(localized: "capture.preview.noStitchedImage"),
                    systemImage: "rectangle.on.rectangle",
                    description: Text("capture.preview.incompleteStitchHelp")
                )
                Button("capture.preview.openOriginalFrames", systemImage: "photo.on.rectangle") {
                    previewContentMode = .frames
                }
                .buttonStyle(.bordered)
            }
        default:
            ContentUnavailableView(
                String(localized: "capture.preview.noFrame"),
                systemImage: "camera.viewfinder",
                description: Text("capture.preview.longCaptureHelp")
            )
        }
    }

    private var previewHeading: String {
        switch previewContentMode {
        case .live: return String(localized: "capture.preview.live")
        case .stitched: return String(localized: "capture.preview.longImage")
        case .frames: return String(localized: "capture.preview.frames")
        case .text: return String(localized: "capture.preview.ocr")
        }
    }

    @ViewBuilder
    private func stitchedPreview(_ stitched: MirroringImageStitchingService.Result) -> some View {
        if previewMode == .fit {
            GeometryReader { proxy in
                Image(nsImage: stitched.image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: proxy.size.width, height: proxy.size.height)
            }
        } else {
            ScrollView([.horizontal, .vertical]) {
                Image(nsImage: stitched.image)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: CGFloat(stitched.cgImage.width) * zoom, height: CGFloat(stitched.cgImage.height) * zoom)
                    .padding(16)
            }
        }
    }

    @ViewBuilder
    private var ocrPreview: some View {
        if let document = controller.ocrDocument {
            VStack(alignment: .leading, spacing: 10) {
                if !document.warnings.isEmpty {
                    DisclosureGroup(
                        String(localized: "capture.preview.unconfirmedOverlapCount", defaultValue: "Uncertain overlap at \(document.warnings.count) frame boundaries"),
                        isExpanded: $showsOCRWarnings
                    ) {
                        Text(document.warnings.joined(separator: "\n"))
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 6)
                    }
                    .font(.caption)
                    .padding(10)
                    .background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 7))
                }
                ScrollView {
                    Text(document.text)
                        .font(.body)
                        .lineSpacing(4)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.bottom, 12)
                }
            }
            .padding(16)
        } else {
            ContentUnavailableView(
                String(localized: "capture.preview.noOCR"),
                systemImage: "text.viewfinder",
                description: Text("capture.preview.fullPageOCRHelp")
            )
        }
    }

    private var displayedFrame: MirroringCaptureService.CapturedFrame? {
        if let frame = selectedSequenceFrame { return frame.frame }
        return controller.frame
    }

    private var selectedSequenceFrame: MirroringScrollService.SequenceFrame? {
        controller.capturedSequence.first(where: { $0.index == selectedSequenceFrameIndex })
    }

    private var incompleteWarning: String? {
        guard let reason = controller.captureStopReason else { return nil }
        switch reason {
        case .probableBottom: return nil
        case .reachedMaximum: return String(localized: "capture.stop.maximum")
        case .scrollEventUnavailable: return String(localized: "capture.stop.scrollUnavailable")
        case .frameCaptureTimedOut: return String(localized: "capture.stop.frameTimeout")
        case .cancelled: return String(localized: "capture.stop.cancelled")
        case .excessiveScrollDisplacement: return String(localized: "capture.stop.excessiveScroll")
        case .unreliableImageOverlap: return String(localized: "capture.stop.unreliableOverlap")
        case .reachedSafetyLimit: return String(localized: "capture.stop.safetyLimit")
        case .captureTimeLimitReached: return String(localized: "capture.stop.timeLimit")
        }
    }

    private var statusColor: Color {
        switch controller.state {
        case .windowAvailable: .green
        case .screenRecordingPermissionRequired, .windowUnavailable, .mirroringNotConnected: .orange
        case .mirroringNotRunning: .secondary
        }
    }
}

private extension MirroringScrollService.CaptureMode {
    var localizedTitle: String {
        switch self {
        case .scrollingScreenshot: String(localized: "capture.mode.scrollingScreenshot")
        case .multiFrameOCR: String(localized: "capture.mode.multiFrameOCR")
        }
    }
}

private extension MirroringScrollService.CaptureMode {
    var localizedButtonTitle: String {
        switch self {
        case .scrollingScreenshot: String(localized: "capture.mode.action.scrollingScreenshot")
        case .multiFrameOCR: String(localized: "capture.mode.action.multiFrameOCR")
        }
    }
}

private extension MirroringScrollService.CaptureStopReason {
    var localizedDescription: String {
        switch self {
        case .reachedMaximum: String(localized: "capture.stop.reason.reachedMaximum")
        case .probableBottom: String(localized: "capture.stop.reason.probableBottom")
        case .scrollEventUnavailable: String(localized: "capture.stop.reason.scrollEventUnavailable")
        case .frameCaptureTimedOut: String(localized: "capture.stop.reason.frameCaptureTimedOut")
        case .cancelled: String(localized: "capture.stop.reason.cancelled")
        case .excessiveScrollDisplacement: String(localized: "capture.stop.reason.excessiveScrollDisplacement")
        case .unreliableImageOverlap: String(localized: "capture.stop.reason.unreliableImageOverlap")
        case .reachedSafetyLimit: String(localized: "capture.stop.reason.reachedSafetyLimit")
        case .captureTimeLimitReached: String(localized: "capture.stop.reason.captureTimeLimitReached")
        }
    }
}

private extension MirroringOCRService.DeduplicationStatus {
    var localizedDescription: String {
        switch self {
        case .verified: String(localized: "capture.ocr.verified")
        case .needsReview: String(localized: "capture.ocr.needsReview")
        case .unavailable: String(localized: "capture.ocr.unavailable")
        }
    }
}

private extension MirroringImageStitchingService.FixedRegionKind {
    var localizedTitle: String {
        switch self {
        case .knownTopChrome: String(localized: "capture.region.knownTopChrome")
        case .knownBottomChrome: String(localized: "capture.region.knownBottomChrome")
        case .detectedStickyTop: String(localized: "capture.region.detectedStickyTop")
        case .detectedStickyBottom: String(localized: "capture.region.detectedStickyBottom")
        }
    }
}

private extension MirroringLivePreviewService.State {
    var localizedTitle: String {
        switch self {
        case .stopped: String(localized: "capture.live.stopped")
        case .starting: String(localized: "capture.live.starting")
        case .running: String(localized: "capture.live.running")
        case .permissionRequired: String(localized: "capture.live.permissionRequired")
        case .unavailable: String(localized: "capture.live.unavailable")
        case .failed: String(localized: "capture.live.failed")
        }
    }
}

#if DEBUG
private extension MirroringScrollService.ScrollExperimentMode {
    var localizedTitle: String {
        switch self {
        case .scrollOnly: String(localized: "capture.scroll.mode.scrollOnly")
        case .syntheticMouseMovedAndScroll: String(localized: "capture.scroll.mode.syntheticMouseMovedAndScroll")
        case .currentBaseline: String(localized: "capture.scroll.mode.currentBaseline")
        }
    }
}
#endif

private extension MirroringImageStitchingService.QualityReport {
    var localizedSummary: String {
        let result = completeness == .probableBottom
            ? String(localized: "capture.stitch.likelyBottom")
            : String(localized: "capture.stitch.partial")
        if let first = unconfirmedFrames.first {
            return String(localized: "capture.stitch.unconfirmed", defaultValue: "Reliably stitched \(stitchedFrameCount)/\(inputFrameCount) frames · Frame \(first.frameIndex + 1) unconfirmed · \(result)")
        }
        return String(localized: "capture.stitch.summary", defaultValue: "Frames stitched: \(stitchedFrameCount)/\(inputFrameCount) · Seams: \(seams.count) · \(result)")
    }
}

private extension MirroringWindowService.WindowDescriptor {
    var localizedDimensions: String {
        String(localized: "capture.format.dimensions", defaultValue: "\(Int(bounds.width.rounded())) × \(Int(bounds.height.rounded()))")
    }
}
