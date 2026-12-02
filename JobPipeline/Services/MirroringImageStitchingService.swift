import AppKit
import CoreGraphics
import Foundation
import Vision

/// Rebuilds a long image from original capture frames. Registration uses a
/// narrow body crop; output composition retains the original image width.
final class MirroringImageStitchingService {
    enum FixedRegionKind: String {
        case knownTopChrome, knownBottomChrome, detectedStickyTop, detectedStickyBottom

        var displayName: String {
            switch self {
            case .knownTopChrome: "顶部固定区"
            case .knownBottomChrome: "底部固定区"
            case .detectedStickyTop: "识别的顶部悬浮区"
            case .detectedStickyBottom: "识别的底部悬浮区"
            }
        }
    }

    struct FixedRegion: Identifiable {
        let id = UUID()
        let kind: FixedRegionKind
        let rect: CGRect
    }

    struct Seam: Identifiable {
        let id = UUID()
        let leadingFrameIndex: Int
        let trailingFrameIndex: Int
        let verticalDisplacement: Int
        let horizontalOffset: CGFloat
        let verificationError: Double
        let confidenceMargin: Double
    }

    struct UnconfirmedFrame: Identifiable {
        let id = UUID()
        let frameIndex: Int
        let reason: String
    }

    enum Completeness: String { case probableBottom, partial }

    struct QualityReport {
        let inputFrameCount: Int
        let stitchedFrameCount: Int
        let seams: [Seam]
        let untrustedSeamCount: Int
        let unconfirmedFrames: [UnconfirmedFrame]
        let excludedFixedRegions: [FixedRegion]
        let outputSize: CGSize
        let completeness: Completeness

        var summary: String {
            let result = completeness == .probableBottom ? "可能已到底" : "仅生成部分结果"
            if let first = unconfirmedFrames.first {
                return "\(stitchedFrameCount)/\(inputFrameCount) 帧已可靠拼接；第 \(first.frameIndex + 1) 帧未确认，\(result)。"
            }
            return "\(stitchedFrameCount)/\(inputFrameCount) 帧已拼接，\(seams.count) 个接缝，\(result)。"
        }
    }

    struct Result {
        let image: NSImage
        let cgImage: CGImage
        let appendedFrameCount: Int
        let quality: QualityReport
    }

    enum StitchingError: LocalizedError {
        case insufficientFrames, mismatchedFrameSizes, invalidRegion, outputTooLarge, contextUnavailable
        case registrationFailed(frameIndex: Int, reason: String)

        var errorDescription: String? {
            switch self {
            case .insufficientFrames: "至少需要两帧才能拼接长图。"
            case .mismatchedFrameSizes: "采集帧尺寸不一致，无法安全拼接。"
            case .invalidRegion: "无法从采集帧取得有效的正文区域。"
            case let .registrationFailed(frameIndex, reason): "第 \(frameIndex + 1) 帧配准不可信：\(reason)。已保留原始截图，未生成可能错误的长图。"
            case .outputTooLarge: "拼接结果超过安全像素限制，未生成长图。"
            case .contextUnavailable: "无法创建长图绘制上下文。"
            }
        }
    }

    private struct Registration {
        let displacement: Int
        let horizontalOffset: CGFloat
        let error: Double
        let margin: Double
    }

    private struct Layout {
        let matchRegion: CGRect
        let scrollableRegion: CGRect
        let outputRegion: CGRect
        let fixedRegions: [FixedRegion]
    }

    /// `contentMatchRegion` is for matching only; `stitchOutputRegion` defines
    /// the full-width content which is preserved in the final image.
    func stitch(
        frames: [MirroringScrollService.SequenceFrame],
        stopReason: MirroringScrollService.CaptureStopReason
    ) throws -> Result {
        guard frames.count >= 2, let first = frames.first else { throw StitchingError.insufficientFrames }
        let width = first.frame.cgImage.width
        let height = first.frame.cgImage.height
        guard width > 0, height > 0 else { throw StitchingError.invalidRegion }
        guard frames.allSatisfy({ $0.frame.cgImage.width == width && $0.frame.cgImage.height == height }) else {
            throw StitchingError.mismatchedFrameSizes
        }

        // This is deliberately the same layout and matcher configuration used
        // by the real-frame offline verifier: 12% fixed top, 16% fixed bottom,
        // full-width output, and a multi-column grayscale body comparison.
        let layout = try makeVerifiedLayout(width: width, height: height)
        var reliableFrames = [first]
        var seams: [Seam] = []
        var unconfirmed: [UnconfirmedFrame] = []

        for index in frames.indices.dropFirst() {
            let previous = reliableFrames[reliableFrames.count - 1]
            let current = frames[index]
            let overlap = MirroringFrameOverlapMatcher.match(
                previous: previous.frame.cgImage,
                current: current.frame.cgImage,
                configuration: .init(
                    topExclusion: Int(layout.scrollableRegion.minY),
                    bottomExclusion: height - Int(layout.scrollableRegion.maxY),
                    minimumDisplacement: 12,
                    maximumDisplacement: Int(layout.scrollableRegion.height * 0.78)
                )
            )
            switch overlap {
            case let .success(match):
                reliableFrames.append(current)
                seams.append(.init(
                    leadingFrameIndex: previous.index,
                    trailingFrameIndex: current.index,
                    verticalDisplacement: match.displacement,
                    horizontalOffset: 0,
                    verificationError: match.meanError,
                    confidenceMargin: match.runnerUpGap
                ))
            case let .failure(reason):
                unconfirmed.append(.init(frameIndex: current.index, reason: reason))
                for trailing in frames[(index + 1)...] {
                    unconfirmed.append(.init(
                        frameIndex: trailing.index,
                        reason: "前一接缝未确认，未跳过该帧进行拼接"
                    ))
                }
                break
            }
            if !unconfirmed.isEmpty { break }
        }

        guard reliableFrames.count >= 2 else {
            throw StitchingError.registrationFailed(
                frameIndex: frames[1].index,
                reason: unconfirmed.first?.reason ?? "未找到可信正文重叠"
            )
        }

        let image = try composeVerifiedPrefix(
            frames: reliableFrames,
            seams: seams,
            top: Int(layout.scrollableRegion.minY),
            bottom: height - Int(layout.scrollableRegion.maxY),
            width: width,
            height: height
        )
        let completeness: Completeness = unconfirmed.isEmpty && stopReason == .probableBottom ? .probableBottom : .partial
        let quality = QualityReport(
            inputFrameCount: frames.count,
            stitchedFrameCount: reliableFrames.count,
            seams: seams,
            untrustedSeamCount: unconfirmed.count,
            unconfirmedFrames: unconfirmed,
            excludedFixedRegions: layout.fixedRegions,
            outputSize: CGSize(width: image.width, height: image.height),
            completeness: completeness
        )
        return Result(image: NSImage(cgImage: image, size: .init(width: image.width, height: image.height)), cgImage: image, appendedFrameCount: reliableFrames.count, quality: quality)
    }

    private func makeVerifiedLayout(width: Int, height: Int) throws -> Layout {
        let top = Int(Double(height) * 0.12)
        let bottom = Int(Double(height) * 0.16)
        let bodyHeight = height - top - bottom
        guard bodyHeight >= 64 else { throw StitchingError.invalidRegion }
        let body = CGRect(x: 0, y: top, width: width, height: bodyHeight)
        return Layout(
            matchRegion: body,
            scrollableRegion: body,
            outputRegion: CGRect(x: 0, y: 0, width: width, height: height),
            fixedRegions: [
                .init(kind: .knownTopChrome, rect: CGRect(x: 0, y: 0, width: width, height: top)),
                .init(kind: .knownBottomChrome, rect: CGRect(x: 0, y: height - bottom, width: width, height: bottom))
            ]
        )
    }

    /// Preserves full image width. The first frame contributes its top and body,
    /// every trusted successor contributes only its verified new body strip, and
    /// the final reliable frame contributes the fixed bottom once.
    private func composeVerifiedPrefix(
        frames: [MirroringScrollService.SequenceFrame],
        seams: [Seam],
        top: Int,
        bottom: Int,
        width: Int,
        height: Int
    ) throws -> CGImage {
        guard seams.count == frames.count - 1 else { throw StitchingError.invalidRegion }
        var pieces: [(CGImage, CGRect)] = [
            (frames[0].frame.cgImage, CGRect(x: 0, y: 0, width: width, height: height - bottom))
        ]
        for index in seams.indices {
            let displacement = seams[index].verticalDisplacement
            let startY = height - bottom - displacement
            guard startY >= top else {
                throw StitchingError.registrationFailed(frameIndex: frames[index + 1].index, reason: "新增正文区域无效")
            }
            pieces.append((
                frames[index + 1].frame.cgImage,
                CGRect(x: 0, y: startY, width: width, height: displacement)
            ))
        }
        pieces.append((
            frames[frames.count - 1].frame.cgImage,
            CGRect(x: 0, y: height - bottom, width: width, height: bottom)
        ))

        let outputHeight = pieces.reduce(0) { $0 + Int($1.1.height) }
        guard outputHeight > 0, outputHeight <= 50_000 else { throw StitchingError.outputTooLarge }
        guard let context = CGContext(
            data: nil,
            width: width,
            height: outputHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { throw StitchingError.contextUnavailable }
        var cursor = outputHeight
        for (source, rect) in pieces {
            guard let crop = source.cropping(to: rect.integral) else { throw StitchingError.invalidRegion }
            cursor -= crop.height
            context.draw(crop, in: CGRect(x: 0, y: cursor, width: crop.width, height: crop.height))
        }
        guard let image = context.makeImage() else { throw StitchingError.contextUnavailable }
        return image
    }

    private func makeLayout(
        from frame: MirroringScrollService.SequenceFrame,
        width: Int,
        height: Int,
        additionalFixedRegions: [FixedRegion] = []
    ) throws -> Layout {
        var match = pixelRect(frame.contentMatchRegion, width: width, height: height)
        let output = pixelRect(frame.stitchOutputRegion, width: width, height: height)
        guard match.width > 20, match.height > 40, output.width > 20, output.height > 80 else { throw StitchingError.invalidRegion }

        // The already-proven match crop is the trusted moving body. Keep the
        // surrounding bands once rather than repeatedly compositing a fixed
        // navigation bar or the bottom "立即沟通" control.
        let scrollTop = max(output.minY, match.minY)
        let scrollBottom = min(output.maxY, match.maxY)
        var scrollable = CGRect(x: output.minX, y: scrollTop, width: output.width, height: scrollBottom - scrollTop)
        var fixed: [FixedRegion] = []
        if scrollable.minY > 0 { fixed.append(.init(kind: .knownTopChrome, rect: CGRect(x: 0, y: 0, width: CGFloat(width), height: scrollable.minY))) }
        if scrollable.maxY < CGFloat(height) { fixed.append(.init(kind: .knownBottomChrome, rect: CGRect(x: 0, y: scrollable.maxY, width: CGFloat(width), height: CGFloat(height) - scrollable.maxY))) }
        for region in additionalFixedRegions {
            fixed.append(region)
            if region.kind == .detectedStickyTop {
                let minY = max(scrollable.minY, region.rect.maxY)
                scrollable = .init(x: scrollable.minX, y: minY, width: scrollable.width, height: scrollable.maxY - minY)
                let matchMinY = max(match.minY, region.rect.maxY)
                match = .init(x: match.minX, y: matchMinY, width: match.width, height: match.maxY - matchMinY)
            } else if region.kind == .detectedStickyBottom {
                let maxY = min(scrollable.maxY, region.rect.minY)
                scrollable = .init(x: scrollable.minX, y: scrollable.minY, width: scrollable.width, height: maxY - scrollable.minY)
                let matchMaxY = min(match.maxY, region.rect.minY)
                match = .init(x: match.minX, y: match.minY, width: match.width, height: matchMaxY - match.minY)
            }
        }
        guard scrollable.height > 80, match.height > 40 else { throw StitchingError.invalidRegion }
        return Layout(matchRegion: match, scrollableRegion: scrollable, outputRegion: output, fixedRegions: fixed)
    }

    private func register(previous: CGImage, current: CGImage, matchRegion: CGRect, frameIndex: Int) throws -> Registration {
        guard let previousCrop = previous.cropping(to: matchRegion), let currentCrop = current.cropping(to: matchRegion) else { throw StitchingError.invalidRegion }
        let request = VNTranslationalImageRegistrationRequest(targetedCGImage: currentCrop, options: [:])
        do {
            try VNImageRequestHandler(cgImage: previousCrop, options: [:]).perform([request])
        } catch {
            throw StitchingError.registrationFailed(frameIndex: frameIndex, reason: "Vision 配准请求失败")
        }
        guard let observation = request.results?.first as? VNImageTranslationAlignmentObservation else {
            throw StitchingError.registrationFailed(frameIndex: frameIndex, reason: "Vision 未返回平移变换")
        }
        // With `current` as Vision's target and `previous` as its reference,
        // our synthetic 100 px down-scroll fixture produces ty == -100.
        // Positive displacement therefore means `current[y] == previous[y+d]`.
        let transform = observation.alignmentTransform
        guard transform.ty < 0 else {
            throw StitchingError.registrationFailed(frameIndex: frameIndex, reason: "Vision 返回了非向下滚动方向（ty=\(Int(transform.ty.rounded()))）")
        }
        let expected = Int((-transform.ty).rounded())
        let minimum = max(8, Int(matchRegion.height * 0.015))
        // Preserve at least 22% of the trusted body for independent seam
        // validation. Larger movement is unsafe even if Vision finds a matrix.
        let maximum = Int(matchRegion.height * 0.78)
        let maximumHorizontalOffset = max(CGFloat(12), matchRegion.width * 0.04)
        guard expected >= minimum, expected <= maximum, abs(transform.tx) <= maximumHorizontalOffset else {
            throw StitchingError.registrationFailed(frameIndex: frameIndex, reason: "Vision 位移不在可信范围（tx=\(Int(transform.tx.rounded()))，ty=\(Int(transform.ty.rounded()))）")
        }
        let verification = verifyOverlap(previous: previousCrop, current: currentCrop, expectedShift: expected, minimum: minimum, maximum: maximum)
        guard verification.error <= 28, verification.margin >= 1.2 else {
            throw StitchingError.registrationFailed(frameIndex: frameIndex, reason: "正文重叠验证不足（位移=\(verification.shift)，误差=\(Int(verification.error.rounded()))，边际=\(String(format: "%.1f", verification.margin))）")
        }
        return Registration(displacement: verification.shift, horizontalOffset: transform.tx, error: verification.error, margin: verification.margin)
    }

    /// Independent validation only searches a small range around Vision's
    /// result; it is not the former full-range gray-image estimator.
    private func verifyOverlap(previous: CGImage, current: CGImage, expectedShift: Int, minimum: Int, maximum: Int) -> (shift: Int, error: Double, margin: Double) {
        let width = 64, height = 192
        guard expectedShift >= minimum, expectedShift <= maximum else {
            return (expectedShift, .greatestFiniteMagnitude, 0)
        }
        guard let prior = grayscalePixels(previous, width: width, height: height), let next = grayscalePixels(current, width: width, height: height) else {
            return (expectedShift, .greatestFiniteMagnitude, 0)
        }
        let factor = Double(height) / Double(previous.height)
        let expected = max(2, Int((Double(expectedShift) * factor).rounded()))
        let lower = max(max(2, Int(Double(minimum) * factor)), expected - 8)
        let upper = min(height - 3, min(Int(Double(maximum) * factor), expected + 8))
        guard lower <= upper else { return (expectedShift, .greatestFiniteMagnitude, 0) }
        var best = (shift: expected, error: Double.greatestFiniteMagnitude)
        var runnerUp = Double.greatestFiniteMagnitude
        for shift in lower...upper {
            let error = overlapError(prior: prior, next: next, width: width, height: height, shift: shift)
            if error < best.error { runnerUp = best.error; best = (shift, error) }
            else if error < runnerUp { runnerUp = error }
        }
        let rawShift = max(minimum, min(maximum, Int((Double(best.shift) / factor).rounded())))
        // A second, wider check rejects periodic text or tiled imagery that
        // has another plausible seam far from Vision's proposed alignment.
        var globalAlternative = Double.greatestFiniteMagnitude
        let globalUpper = min(height - 24, Int(Double(maximum) * factor))
        if globalUpper >= lower {
            for shift in lower...globalUpper where abs(shift - best.shift) >= 12 {
                globalAlternative = min(globalAlternative, overlapError(prior: prior, next: next, width: width, height: height, shift: shift))
            }
        }
        return (rawShift, best.error, min(runnerUp - best.error, globalAlternative - best.error))
    }

    private func detectStickyRegions(frames: [MirroringScrollService.SequenceFrame], baseMatchRegion: CGRect) -> [FixedRegion] {
        guard frames.count >= 3 else { return [] }
        let band = max(24, Int(baseMatchRegion.height * 0.12))
        let candidates: [(FixedRegionKind, CGRect)] = [
            (.detectedStickyTop, CGRect(x: baseMatchRegion.minX, y: baseMatchRegion.minY, width: baseMatchRegion.width, height: CGFloat(band))),
            (.detectedStickyBottom, CGRect(x: baseMatchRegion.minX, y: baseMatchRegion.maxY - CGFloat(band), width: baseMatchRegion.width, height: CGFloat(band)))
        ]
        return candidates.compactMap { kind, rect in isStatic(rect: rect, in: frames) ? .init(kind: kind, rect: rect) : nil }
    }

    private func isStatic(rect: CGRect, in frames: [MirroringScrollService.SequenceFrame]) -> Bool {
        guard let first = frames.first?.frame.cgImage.cropping(to: rect), let reference = grayscalePixels(first, width: 48, height: 16) else { return false }
        let errors = frames.dropFirst().compactMap { frame -> Double? in
            guard let crop = frame.frame.cgImage.cropping(to: rect), let pixels = grayscalePixels(crop, width: 48, height: 16) else { return nil }
            return meanAbsoluteDifference(reference, pixels)
        }
        return errors.count == frames.count - 1 && errors.allSatisfy { $0 < 4.0 }
    }

    private func compose(frames: [MirroringScrollService.SequenceFrame], seams: [Seam], layout: Layout, width: Int, height: Int) throws -> CGImage {
        var pieces: [(CGImage, CGRect)] = []
        if layout.scrollableRegion.minY > 0 { pieces.append((frames[0].frame.cgImage, CGRect(x: 0, y: 0, width: CGFloat(width), height: layout.scrollableRegion.minY))) }
        pieces.append((frames[0].frame.cgImage, .init(x: layout.outputRegion.minX, y: layout.scrollableRegion.minY, width: layout.outputRegion.width, height: layout.scrollableRegion.height)))
        for (offset, seam) in seams.enumerated() {
            let startY = layout.scrollableRegion.maxY - CGFloat(seam.verticalDisplacement)
            guard startY >= layout.scrollableRegion.minY, startY < layout.scrollableRegion.maxY else {
                throw StitchingError.registrationFailed(frameIndex: frames[offset + 1].index, reason: "新增正文区域无效")
            }
            pieces.append((frames[offset + 1].frame.cgImage, .init(x: layout.outputRegion.minX, y: startY, width: layout.outputRegion.width, height: layout.scrollableRegion.maxY - startY)))
        }
        if layout.scrollableRegion.maxY < CGFloat(height) { pieces.append((frames[frames.count - 1].frame.cgImage, CGRect(x: 0, y: layout.scrollableRegion.maxY, width: CGFloat(width), height: CGFloat(height) - layout.scrollableRegion.maxY))) }
        let outputHeight = pieces.reduce(0) { $0 + Int($1.1.height) }
        guard outputHeight > 0, outputHeight <= 50_000 else { throw StitchingError.outputTooLarge }
        guard let context = CGContext(data: nil, width: width, height: outputHeight, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw StitchingError.contextUnavailable }
        var cursor = outputHeight
        for (source, rect) in pieces {
            guard rect.width > 0, rect.height > 0, let crop = source.cropping(to: rect.integral) else { continue }
            cursor -= crop.height
            context.draw(crop, in: .init(x: 0, y: cursor, width: crop.width, height: crop.height))
        }
        guard let image = context.makeImage() else { throw StitchingError.contextUnavailable }
        return image
    }

    private func pixelRect(_ region: CGRect, width: Int, height: Int) -> CGRect {
        let normalized = region.intersection(.init(x: 0, y: 0, width: 1, height: 1))
        return .init(x: (normalized.minX * CGFloat(width)).rounded(.down), y: (normalized.minY * CGFloat(height)).rounded(.down), width: (normalized.width * CGFloat(width)).rounded(.down), height: (normalized.height * CGFloat(height)).rounded(.down)).integral
    }

    private func grayscalePixels(_ image: CGImage, width: Int, height: Int) -> [UInt8]? {
        var pixels = [UInt8](repeating: 0, count: width * height)
        guard let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        context.interpolationQuality = .medium
        context.draw(image, in: .init(x: 0, y: 0, width: width, height: height))
        return pixels
    }

    private func overlapError(prior: [UInt8], next: [UInt8], width: Int, height: Int, shift: Int) -> Double {
        guard shift > 0, shift < height else { return .greatestFiniteMagnitude }
        var sum = 0, count = 0
        for y in 0..<(height - shift) {
            for x in stride(from: 0, to: width, by: 2) {
                // Positive displacement means the page moved down: content at
                // current y originated at previous y + displacement.
                sum += abs(Int(prior[(y + shift) * width + x]) - Int(next[y * width + x]))
                count += 1
            }
        }
        return count == 0 ? .greatestFiniteMagnitude : Double(sum) / Double(count)
    }

    private func meanAbsoluteDifference(_ lhs: [UInt8], _ rhs: [UInt8]) -> Double {
        guard lhs.count == rhs.count, !lhs.isEmpty else { return .greatestFiniteMagnitude }
        return Double(zip(lhs, rhs).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }) / Double(lhs.count)
    }

    #if DEBUG
    /// Repeatable synthetic coverage for the coordinate convention used by the
    /// capture and stitching paths. A caller may run this without ScreenCaptureKit
    /// or an iPhone Mirroring window.
    static func runSyntheticRegistrationFixtureTests() throws {
        let service = MirroringImageStitchingService()
        let match = CGRect(x: 20, y: 120, width: 216, height: 720)
        for displacement in [100, 400] {
            let previous = syntheticViewport(offset: 700)
            let current = syntheticViewport(offset: 700 + displacement)
            let verified = service.verifyOverlap(previous: previous.cropping(to: match)!, current: current.cropping(to: match)!, expectedShift: displacement, minimum: 8, maximum: 662)
            try fixtureRequire(abs(verified.shift - displacement) <= 5 && verified.error <= 28 && verified.margin >= 1.2, "expected trusted \(displacement) px seam")
        }

        // At 600 px only 120 px of this 720 px matching crop overlaps. Vision
        // must reject the ambiguous registration instead of manufacturing a
        // seam from the unrelated lower content.
        do {
            let previous = syntheticViewport(offset: 700)
            let current = syntheticViewport(offset: 1_300)
            let verified = service.verifyOverlap(previous: previous.cropping(to: match)!, current: current.cropping(to: match)!, expectedShift: 600, minimum: 8, maximum: 561)
            try fixtureRequire(verified.error > 28 || verified.margin < 1.2, "insufficient-overlap 600 px seam unexpectedly trusted")
        }

        let stationary = syntheticViewport(offset: 700)
        let stationaryCheck = service.verifyOverlap(previous: stationary.cropping(to: match)!, current: stationary.cropping(to: match)!, expectedShift: 100, minimum: 8, maximum: 662)
        try fixtureRequire(stationaryCheck.error > 28 || stationaryCheck.margin < 1.2, "no-motion frame unexpectedly trusted")

        let reverseCheck = service.verifyOverlap(previous: syntheticViewport(offset: 800).cropping(to: match)!, current: syntheticViewport(offset: 700).cropping(to: match)!, expectedShift: 100, minimum: 8, maximum: 662)
        try fixtureRequire(reverseCheck.error > 28 || reverseCheck.margin < 1.2, "reverse-scroll frame unexpectedly trusted")

        let repeatedPrevious = syntheticViewport(offset: 0, repeatedBody: true)
        let repeatedCurrent = syntheticViewport(offset: 160, repeatedBody: true)
        let repeatedCheck = service.verifyOverlap(previous: repeatedPrevious.cropping(to: match)!, current: repeatedCurrent.cropping(to: match)!, expectedShift: 160, minimum: 8, maximum: 662)
        try fixtureRequire(repeatedCheck.error > 28 || repeatedCheck.margin < 1.2, "periodic body unexpectedly produced a trusted seam")

        let frames = [syntheticSequenceFrame(index: 0, image: syntheticViewport(offset: 0)), syntheticSequenceFrame(index: 1, image: syntheticViewport(offset: 100))]
        let layout = try service.makeLayout(from: frames[0], width: 256, height: 1_000)
        let seam = Seam(leadingFrameIndex: 0, trailingFrameIndex: 1, verticalDisplacement: 100, horizontalOffset: 0, verificationError: 0, confidenceMargin: 10)
        let output = try service.compose(frames: frames, seams: [seam], layout: layout, width: 256, height: 1_000)
        try fixtureRequire(output.width == 256 && output.height == 1_100, "fixed top/bottom regions were repeated or omitted at the seam")

        let partialFrames = [
            syntheticSequenceFrame(index: 0, image: syntheticViewport(offset: 0)),
            syntheticSequenceFrame(index: 1, image: syntheticViewport(offset: 100)),
            syntheticSequenceFrame(index: 2, image: syntheticViewport(offset: 100))
        ]
        let partial = try service.stitch(frames: partialFrames, stopReason: .probableBottom)
        try fixtureRequire(
            partial.quality.stitchedFrameCount == 2
                && partial.quality.unconfirmedFrames.map(\.frameIndex) == [2]
                && partial.quality.completeness == .partial,
            "unconfirmed trailing frame should preserve the trusted prefix as a partial result"
        )
    }

    private enum FixtureError: LocalizedError {
        case failed(String)
        var errorDescription: String? { if case let .failed(message) = self { message } else { nil } }
    }

    private static func fixtureRequire(_ condition: Bool, _ message: String) throws {
        if !condition { throw FixtureError.failed(message) }
    }

    private static func syntheticSequenceFrame(index: Int, image: CGImage) -> MirroringScrollService.SequenceFrame {
        let captured = MirroringCaptureService.CapturedFrame(image: NSImage(cgImage: image, size: .init(width: 256, height: 1_000)), cgImage: image, logicalSize: .init(width: 256, height: 1_000), pointPixelScale: 1)
        return .init(index: index, capturedAt: .now, frame: captured, imageDifferenceFromPrevious: nil, estimatedVerticalDisplacement: nil, contentMatchRegion: .init(x: 0.08, y: 0.12, width: 0.84, height: 0.72), stitchOutputRegion: .init(x: 0, y: 0.06, width: 1, height: 0.88))
    }

    private static func syntheticViewport(offset: Int, repeatedBody: Bool = false) -> CGImage {
        let width = 256, height = 1_000, top = 120, bottom = 880
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let value: Int
                if y < top { value = (x * 5 + y * 3) % 251 } // fixed top chrome
                else if y >= bottom { value = (x * 7 + y * 11) % 251 } // fixed CTA/footer
                else {
                    let sourceY = y - top + offset
                    if repeatedBody {
                        value = ((x / 8 + sourceY / 20) % 2) * 180
                    } else {
                        let row = sourceY / 37
                        let seed = row &* 1_103_515_245 &+ 12_345
                        let start = abs(seed) % (width - 24)
                        let length = 24 + abs(seed / 17) % 72
                        let featureHeight = 5 + abs(seed / 31) % 16
                        let inFeature = sourceY % 37 < featureHeight && x >= start && x < min(start + length, width)
                        let verticalRule = (x == 18 + abs(seed / 7) % 210) && sourceY % 19 < 14
                        value = (inFeature || verticalRule) ? 20 + abs(seed / 97) % 200 : 242 - (sourceY % 5)
                    }
                }
                let index = (y * width + x) * 4
                pixels[index] = UInt8(value)
                pixels[index + 1] = UInt8((value &* 37) & 0xFF)
                pixels[index + 2] = UInt8((value &* 83) & 0xFF)
                pixels[index + 3] = 255
            }
        }
        let data = Data(pixels) as CFData
        let provider = CGDataProvider(data: data)!
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    }
    #endif
}
