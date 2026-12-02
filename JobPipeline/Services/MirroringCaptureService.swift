import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit

@MainActor
final class MirroringCaptureService {
    struct CapturedFrame {
        let image: NSImage
        let cgImage: CGImage
        let logicalSize: CGSize
        let pointPixelScale: CGFloat
    }

    func capture(
        window descriptor: MirroringWindowService.WindowDescriptor,
        using windowService: MirroringWindowService,
        timeoutMilliseconds: Int? = nil
    ) async throws -> CapturedFrame {
        guard CGPreflightScreenCaptureAccess() else {
            throw MirroringCaptureError.screenRecordingPermissionRequired
        }

        let window = try await windowService.shareableWindow(for: descriptor)
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let pointPixelScale = max(CGFloat(filter.pointPixelScale), 1)
        let configuration = SCStreamConfiguration()
        configuration.showsCursor = false
        configuration.width = max(Int((descriptor.bounds.width * pointPixelScale).rounded(.up)), 1)
        configuration.height = max(Int((descriptor.bounds.height * pointPixelScale).rounded(.up)), 1)

        do {
            let cgImage: CGImage
            if let timeoutMilliseconds {
                cgImage = try await captureImage(
                    contentFilter: filter,
                    configuration: configuration,
                    timeoutMilliseconds: timeoutMilliseconds
                )
            } else {
                cgImage = try await SCScreenshotManager.captureImage(
                    contentFilter: filter,
                    configuration: configuration
                )
            }
            return CapturedFrame(
                image: NSImage(cgImage: cgImage, size: descriptor.bounds.size),
                cgImage: cgImage,
                logicalSize: descriptor.bounds.size,
                pointPixelScale: pointPixelScale
            )
        } catch {
            throw MirroringCaptureError.captureFailed(error.localizedDescription)
        }
    }

    private func captureImage(
        contentFilter: SCContentFilter,
        configuration: SCStreamConfiguration,
        timeoutMilliseconds: Int
    ) async throws -> CGImage {
        try await withThrowingTaskGroup(of: CGImage.self) { group in
            group.addTask {
                try await SCScreenshotManager.captureImage(
                    contentFilter: contentFilter,
                    configuration: configuration
                )
            }
            group.addTask {
                try await Task.sleep(for: .milliseconds(timeoutMilliseconds))
                throw MirroringCaptureError.captureTimedOut
            }
            guard let image = try await group.next() else {
                throw MirroringCaptureError.captureTimedOut
            }
            group.cancelAll()
            return image
        }
    }

    func requestScreenRecordingAccess() -> Bool {
        CGRequestScreenCaptureAccess()
    }
}

enum MirroringCaptureError: LocalizedError {
    case screenRecordingPermissionRequired
    case captureFailed(String)
    case captureTimedOut

    var errorDescription: String? {
        switch self {
        case .screenRecordingPermissionRequired:
            "需要在“系统设置 → 隐私与安全性 → 屏幕与系统音频录制”中允许 JobPipeline。"
        case let .captureFailed(message):
            "截图失败：\(message)"
        case .captureTimedOut:
            "截图等待超时。"
        }
    }
}
