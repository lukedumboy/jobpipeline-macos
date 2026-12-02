import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit

@MainActor
final class MirroringWindowService {
    struct WindowDescriptor: Identifiable, Equatable {
        let id: CGWindowID
        let ownerPID: pid_t
        let ownerName: String
        let bounds: CGRect

        var sizeDescription: String {
            "\(Int(bounds.width.rounded())) × \(Int(bounds.height.rounded()))"
        }
    }

    enum State: Equatable {
        case screenRecordingPermissionRequired
        case mirroringNotRunning
        case mirroringNotConnected
        case windowUnavailable(WindowDescriptor, reason: String)
        case windowAvailable(WindowDescriptor)
    }

    #if DEBUG
    /// A conservative hit-test result for the private, Debug-only background
    /// scroll experiment. A directed WindowServer event still uses its point
    /// for routing, so a covered mirror must never receive a test event.
    enum BackgroundScrollVisibility: Equatable {
        case visible(targetPoint: CGPoint)
        case occluded(occludingOwner: String?)
        case unavailable
    }
    #endif

    func inspect() async -> State {
        // This only reads TCC state. Permission requests remain an explicit
        // user action in MirroringCaptureService.
        guard CGPreflightScreenCaptureAccess() else {
            return .screenRecordingPermissionRequired
        }

        guard let application = mirroringApplication() else {
            return .mirroringNotRunning
        }

        guard let window = windowDescriptor(for: application.processIdentifier) else {
            return .mirroringNotConnected
        }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard content.windows.contains(where: { $0.windowID == window.id }) else {
                return .windowUnavailable(
                    window,
                    reason: "镜像窗口没有出现在 ScreenCaptureKit 的可共享窗口列表中。"
                )
            }
        } catch {
            return .windowUnavailable(window, reason: error.localizedDescription)
        }
        return .windowAvailable(window)
    }

    func shareableWindow(for descriptor: WindowDescriptor) async throws -> SCWindow {
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        } catch {
            throw MirroringWindowError.shareableContentUnavailable(error.localizedDescription)
        }
        guard let window = content.windows.first(where: { $0.windowID == descriptor.id }) else {
            throw MirroringWindowError.windowNoLongerAvailable
        }
        return window
    }

    func mirroringApplication() -> NSRunningApplication? {
        NSWorkspace.shared.runningApplications.first(where: isMirroringApplication)
    }

    func isMirroringApplication(_ application: NSRunningApplication) -> Bool {
        application.bundleIdentifier == "com.apple.ScreenContinuity"
            || application.localizedName?.localizedCaseInsensitiveContains("iPhone Mirroring") == true
            || application.executableURL?.lastPathComponent.localizedCaseInsensitiveContains("iPhone Mirroring") == true
    }

    #if DEBUG
    /// Finds a point inside the window that is topmost at that exact point.
    /// This intentionally refuses fully covered windows rather than risking a
    /// scroll in whichever application happens to cover the mirror.
    func backgroundScrollVisibility(for descriptor: WindowDescriptor) -> BackgroundScrollVisibility {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let rawWindows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]],
              rawWindows.contains(where: { ($0[kCGWindowNumber as String] as? CGWindowID) == descriptor.id }) else {
            return .unavailable
        }

        let candidates = [0.40, 0.50, 0.60].map { fraction in
            CGPoint(x: descriptor.bounds.midX, y: descriptor.bounds.minY + descriptor.bounds.height * fraction)
        }
        var firstOccludingOwner: String?
        for point in candidates {
            for entry in rawWindows {
                let identifier = entry[kCGWindowNumber as String] as? CGWindowID
                guard let bounds = windowBounds(from: entry), bounds.contains(point) else { continue }
                if identifier == descriptor.id {
                    return .visible(targetPoint: point)
                }
                let layer = entry[kCGWindowLayer as String] as? Int ?? 0
                let alpha = entry[kCGWindowAlpha as String] as? CGFloat ?? 0
                guard layer == 0, alpha > 0.05 else { continue }
                if firstOccludingOwner == nil {
                    firstOccludingOwner = entry[kCGWindowOwnerName as String] as? String
                }
                break
            }
        }
        return .occluded(occludingOwner: firstOccludingOwner)
    }
    #endif

    private func windowDescriptor(for pid: pid_t) -> WindowDescriptor? {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let rawWindows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }

        return rawWindows.compactMap { entry -> WindowDescriptor? in
            guard let ownerPID = entry[kCGWindowOwnerPID as String] as? pid_t,
                  ownerPID == pid,
                  let windowID = entry[kCGWindowNumber as String] as? CGWindowID,
                  let bounds = windowBounds(from: entry),
                  bounds.width > 1,
                  bounds.height > 1,
                  (entry[kCGWindowAlpha as String] as? CGFloat ?? 0) > 0 else {
                return nil
            }
            let layer = entry[kCGWindowLayer as String] as? Int ?? 0
            guard layer == 0 else { return nil }
            return WindowDescriptor(
                id: windowID,
                ownerPID: ownerPID,
                ownerName: entry[kCGWindowOwnerName as String] as? String ?? "iPhone Mirroring",
                bounds: bounds
            )
        }
        .max { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height }
    }

    private func windowBounds(from entry: [String: Any]) -> CGRect? {
        guard let rawBounds = entry[kCGWindowBounds as String],
              CFGetTypeID(rawBounds as CFTypeRef) == CFDictionaryGetTypeID() else {
            return nil
        }
        return CGRect(dictionaryRepresentation: rawBounds as! CFDictionary)
    }
}

enum MirroringWindowError: LocalizedError {
    case windowNoLongerAvailable
    case shareableContentUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .windowNoLongerAvailable:
            "iPhone Mirroring 窗口已不可用。请重新检测后再试。"
        case let .shareableContentUnavailable(message):
            "ScreenCaptureKit 无法枚举可捕获窗口：\(message)"
        }
    }
}
