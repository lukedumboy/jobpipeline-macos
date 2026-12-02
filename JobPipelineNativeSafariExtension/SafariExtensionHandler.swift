//
//  SafariExtensionHandler.swift
//  JobPipelineNativeSafariExtension
//
//  Created by Luke on 11/22/26.
//

import AppKit
import SafariServices
import os

enum JobCaptureTrace {
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.example.JobPipeline.NativeSafariExtension",
        category: "JobCaptureTrace"
    )
    private static let lock = NSLock()
    private static var requestStartTimes: [String: Date] = [:]
    private static let timestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    static func beginRequest(_ requestId: String) {
        lock.lock()
        requestStartTimes[requestId] = Date()
        if requestStartTimes.count > 32, let oldest = requestStartTimes.keys.first {
            requestStartTimes.removeValue(forKey: oldest)
        }
        lock.unlock()
        log(stage: "read_started", requestId: requestId, status: "waiting")
    }

    static func log(
        stage: String,
        requestId: String? = nil,
        status: String,
        errorCode: String? = nil,
        scriptInstanceId: String? = nil,
        timestamp: String? = nil,
        elapsedMs: Int? = nil
    ) {
        let now = Date()
        let computedElapsedMs: Int?
        if let requestId {
            lock.lock()
            let start = requestStartTimes[requestId]
            lock.unlock()
            computedElapsedMs = start.map { Int(now.timeIntervalSince($0) * 1_000) }
        } else {
            computedElapsedMs = nil
        }

        let timestamp = timestamp ?? timestampFormatter.string(from: now)
        let request = requestId ?? ""
        let elapsed = (elapsedMs ?? computedElapsedMs).map(String.init) ?? ""
        let error = errorCode ?? ""
        let script = scriptInstanceId ?? ""
        logger.log(
            level: status == "failure" ? .error : .info,
            "[JobCaptureTrace] timestamp=\(timestamp, privacy: .public) requestId=\(request, privacy: .public) stage=\(stage, privacy: .public) elapsedMs=\(elapsed, privacy: .public) status=\(status, privacy: .public) errorCode=\(error, privacy: .public) scriptInstanceId=\(script, privacy: .public)"
        )
    }
}

class SafariExtensionHandler: SFSafariExtensionHandler {

    override func messageReceivedFromContainingApp(withName messageName: String, userInfo: [String : Any]?) {
        if messageName == SafariTabLocatorIPC.messageName {
            Task { @MainActor in await locateJobTab(userInfo: userInfo) }
            return
        }
        guard messageName == "jobPipeline.native.showPopover" else {
            JobCaptureTrace.log(stage: "shortcut_error", status: "failure", errorCode: "unsupported_containing_app_message")
            return
        }

        let operationID = userInfo?["operationId"] as? String
        JobCaptureTrace.log(stage: "shortcut_message_received", requestId: operationID, status: "success")
        SFSafariApplication.getActiveWindow { window in
            guard let window else {
                JobCaptureTrace.log(stage: "shortcut_error", requestId: operationID, status: "failure", errorCode: "active_window_unavailable")
                return
            }
            window.getToolbarItem { toolbarItem in
                guard let toolbarItem else {
                    JobCaptureTrace.log(stage: "shortcut_error", requestId: operationID, status: "failure", errorCode: "toolbar_item_unavailable")
                    return
                }
                toolbarItem.showPopover()
                JobCaptureTrace.log(stage: "popover_show_invoked", requestId: operationID, status: "success")
            }
        }
    }

    @MainActor
    private func locateJobTab(userInfo: [String: Any]?) async {
        guard let rawID = userInfo?["operationID"] as? String, let id = UUID(uuidString: rawID),
              let value = userInfo?["url"] as? String, let url = URL(string: value),
              let host = url.host, SafariJobTabIdentity.isBossHost(host),
              let identity = SafariJobTabIdentity(url: url),
              let deadline = userInfo?["deadline"] as? Double,
              let container = NativeJobInboxIPC.containerURL() else { return }
        let directory = SafariTabLocatorIPC.operationDirectory(id: id, in: container)
        func isCurrent() -> Bool {
            Date().timeIntervalSince1970 < deadline && FileManager.default.fileExists(atPath: directory.path)
        }
        guard isCurrent() else { return }
        do {
            try Data().write(to: directory.appendingPathComponent("claimed"), options: .withoutOverwriting)
        } catch {
            return
        }

        let result = await locate(identity, isCurrent: isCurrent)
        if isCurrent() { SafariTabLocatorIPC.write(result, to: directory) }
    }

    @MainActor
    private func locate(_ identity: SafariJobTabIdentity, isCurrent: () -> Bool) async -> SafariTabLocatorIPC.Result {
        let search = await SafariTabLocatorIPC.firstMatchingTab(
            identity,
            windows: SFSafariApplication.allWindows(),
            tabs: { await $0.allTabs() },
            url: { await self.currentURL(of: $0) },
            isCurrent: isCurrent
        )
        let tab: SFSafariTab
        switch search {
        case let .found(match): tab = match
        case let .failed(result): return result
        }
        guard let url = await currentURL(of: tab), SafariJobTabIdentity(url: url) == identity else { return .tabChanged }
        guard isCurrent() else { return .timedOut }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            tab.activate { continuation.resume() }
        }

        guard isCurrent() else { return .timedOut }
        if NSWorkspace.shared.frontmostApplication?.bundleIdentifier != "com.apple.Safari" {
            guard let browser = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Safari").first,
                  browser.activate(options: []) else { return .activationFailed }
        }
        // The native API selects a tab within its window. Verify that the
        // matching page is also selected in Safari's active window.
        guard let window = await SFSafariApplication.activeWindow(),
              let selected = await window.activeTab(),
              let selectedURL = await currentURL(of: selected),
              SafariJobTabIdentity(url: selectedURL) == identity else { return .activationFailed }
        guard isCurrent() else { return .timedOut }
        return .matched
    }

    @MainActor
    private func currentURL(of tab: SFSafariTab) async -> URL? {
        guard let page = await tab.activePage() else { return nil }
        return await withCheckedContinuation { continuation in
            page.getPropertiesWithCompletionHandler { properties in
                continuation.resume(returning: properties?.url)
            }
        }
    }

    override func beginRequest(with context: NSExtensionContext) {
        let request = context.inputItems.first as? NSExtensionItem

        let profile: UUID?
        if #available(iOS 17.0, macOS 14.0, *) {
            profile = request?.userInfo?[SFExtensionProfileKey] as? UUID
        } else {
            profile = request?.userInfo?["profile"] as? UUID
        }

        os_log(.default, "The extension received a request for profile: %@", profile?.uuidString ?? "none")
    }

    override func messageReceived(withName messageName: String, from page: SFSafariPage, userInfo: [String : Any]?) {
        if messageName == "jobPipeline.native.capture.trace" {
            let trace = userInfo?["trace"] as? [String: Any]
            JobCaptureTrace.log(
                stage: trace?["stage"] as? String ?? "js_trace_malformed",
                requestId: trace?["requestId"] as? String,
                status: trace?["status"] as? String ?? "failure",
                errorCode: trace?["errorCode"] as? String,
                scriptInstanceId: trace?["scriptInstanceId"] as? String,
                timestamp: trace?["timestamp"] as? String,
                elapsedMs: trace?["elapsedMs"] as? Int
            )
            return
        }

        if messageName == "jobPipeline.native.exportRawDOM.result" {
            let requestId = userInfo?["requestId"] as? String
            guard let payload = userInfo?["payload"] else {
                JobCaptureTrace.log(
                    stage: "raw_dom_response_received",
                    requestId: requestId,
                    status: "failure",
                    errorCode: "raw_dom_response_missing"
                )
                SafariExtensionViewController.shared.receiveRawDOMExport(
                    requestId: requestId,
                    payload: nil,
                    errorCode: "raw_dom_response_missing"
                )
                return
            }

            // The payload contains user-controlled page data. Deliberately log
            // only its request ID and delivery state, never HTML or extraction
            // content.
            JobCaptureTrace.log(stage: "raw_dom_response_received", requestId: requestId, status: "success")
            SafariExtensionViewController.shared.receiveRawDOMExport(
                requestId: requestId,
                payload: payload,
                errorCode: nil
            )
            return
        }

        guard messageName == "jobPipeline.native.capture.result" else {
            JobCaptureTrace.log(stage: "swift_message_ignored", status: "failure", errorCode: "unsupported_message")
            return
        }

        let requestId = userInfo?["requestId"] as? String
        guard let result = userInfo?["result"] else {
            JobCaptureTrace.log(
                stage: "swift_response_received",
                requestId: requestId,
                status: "failure",
                errorCode: "native_capture_response_missing"
            )
            SafariExtensionViewController.shared.receiveCaptureResult(
                requestId: requestId,
                result: nil,
                errorCode: "native_capture_response_missing"
            )
            return
        }

        JobCaptureTrace.log(stage: "swift_response_received", requestId: requestId, status: "success")

        SafariExtensionViewController.shared.receiveCaptureResult(
            requestId: requestId,
            result: result,
            errorCode: nil
        )
    }

    override func toolbarItemClicked(in window: SFSafariWindow) {
        JobCaptureTrace.log(stage: "toolbar_clicked", status: "success")
    }

    override func validateToolbarItem(in window: SFSafariWindow, validationHandler: @escaping ((Bool, String) -> Void)) {
        validationHandler(true, "")
    }

    override func popoverViewController() -> SFSafariExtensionViewController {
        return SafariExtensionViewController.shared
    }

}
