import AppKit
import Carbon
import Foundation
import SafariServices
import os

final class SafariJobCaptureHotKeyManager {
    private static let safariBundleIdentifier = "com.apple.Safari"
    private static let hotKeyIdentifier = EventHotKeyID(signature: 0x4A504A43, id: 1) // "JPJC"

    private let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.example.JobPipeline",
        category: "JobCaptureTrace"
    )
    private let timestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?

    deinit {
        unregister()
    }

    func register() {
        guard hotKeyRef == nil, eventHandlerRef == nil else { return }

        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let handlerStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            Self.eventHandler,
            1,
            &eventType,
            UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque()),
            &eventHandlerRef
        )
        guard handlerStatus == noErr else {
            trace(stage: "hotkey_registration_failed", status: "failure", errorCode: "install_handler_\(handlerStatus)")
            eventHandlerRef = nil
            return
        }

        var registeredHotKey: EventHotKeyRef?
        let registrationStatus = RegisterEventHotKey(
            UInt32(kVK_ANSI_J),
            UInt32(controlKey | optionKey),
            Self.hotKeyIdentifier,
            GetApplicationEventTarget(),
            0,
            &registeredHotKey
        )
        guard registrationStatus == noErr, let registeredHotKey else {
            trace(stage: "hotkey_registration_failed", status: "failure", errorCode: "register_hotkey_\(registrationStatus)")
            if let eventHandlerRef {
                RemoveEventHandler(eventHandlerRef)
            }
            eventHandlerRef = nil
            return
        }

        hotKeyRef = registeredHotKey
        trace(stage: "hotkey_registration_succeeded", status: "success")
    }

    func unregister() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
    }

    private static let eventHandler: EventHandlerUPP = { _, event, userData in
        guard let event, let userData else { return OSStatus(eventNotHandledErr) }
        let manager = Unmanaged<SafariJobCaptureHotKeyManager>.fromOpaque(userData).takeUnretainedValue()
        return manager.handleHotKeyEvent(event)
    }

    private func handleHotKeyEvent(_ event: EventRef) -> OSStatus {
        var receivedHotKey = EventHotKeyID()
        let parameterStatus = GetEventParameter(
            event,
            EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID),
            nil,
            MemoryLayout<EventHotKeyID>.size,
            nil,
            &receivedHotKey
        )
        guard parameterStatus == noErr,
              receivedHotKey.signature == Self.hotKeyIdentifier.signature,
              receivedHotKey.id == Self.hotKeyIdentifier.id else {
            return OSStatus(eventNotHandledErr)
        }

        let operationID = UUID().uuidString
        trace(stage: "hotkey_pressed", operationID: operationID, status: "success")
        DispatchQueue.main.async { [weak self] in
            self?.handleHotKeyPress(operationID: operationID)
        }
        return noErr
    }

    private func handleHotKeyPress(operationID: String) {
        let isSafariFrontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Self.safariBundleIdentifier
        trace(
            stage: "safari_frontmost_checked",
            operationID: operationID,
            status: isSafariFrontmost ? "success" : "waiting",
            errorCode: isSafariFrontmost ? nil : "safari_not_frontmost"
        )
        guard isSafariFrontmost else { return }

        guard let extensionIdentifier = NativeSafariExtensionIdentifier.current() else {
            trace(stage: "shortcut_error", operationID: operationID, status: "failure", errorCode: "native_extension_identifier_unavailable")
            return
        }

        SFSafariApplication.dispatchMessage(
            withName: "jobPipeline.native.showPopover",
            toExtensionWithIdentifier: extensionIdentifier,
            userInfo: ["operationId": operationID]
        ) { [weak self] error in
            DispatchQueue.main.async {
                if let error {
                    self?.trace(stage: "shortcut_error", operationID: operationID, status: "failure", errorCode: "dispatch_failed_\((error as NSError).code)")
                } else {
                    self?.trace(stage: "shortcut_message_dispatched", operationID: operationID, status: "success")
                }
            }
        }
    }

    private func trace(stage: String, operationID: String? = nil, status: String, errorCode: String? = nil) {
        let timestamp = timestampFormatter.string(from: Date())
        let operation = operationID ?? ""
        let error = errorCode ?? ""
        logger.log(
            level: status == "failure" ? .error : .info,
            "[JobCaptureTrace] timestamp=\(timestamp, privacy: .public) operationId=\(operation, privacy: .public) stage=\(stage, privacy: .public) status=\(status, privacy: .public) errorCode=\(error, privacy: .public)"
        )
    }
}

enum NativeSafariExtensionIdentifier {
    static func current() -> String? {
        guard let plugInsURL = Bundle.main.builtInPlugInsURL,
              let bundleURLs = try? FileManager.default.contentsOfDirectory(
                at: plugInsURL,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
              ) else {
            return nil
        }

        for bundleURL in bundleURLs {
            guard let bundle = Bundle(url: bundleURL),
                  let extensionInfo = bundle.object(forInfoDictionaryKey: "NSExtension") as? [String: Any],
                  let toolbarInfo = extensionInfo["SFSafariToolbarItem"] as? [String: Any],
                  toolbarInfo["Action"] as? String == "Popover",
                  let bundleIdentifier = bundle.bundleIdentifier else {
                continue
            }
            return bundleIdentifier
        }
        return nil
    }
}
