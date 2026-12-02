import CoreGraphics
import Foundation
@preconcurrency import Vision

/// Converts captured Mirroring frames into ordered text without changing the
/// source images. Cross-frame removal is intentionally conservative: uncertain
/// overlap is retained and surfaced as a review warning.
final class MirroringOCRService {
    struct OCRLine: Identifiable {
        let frameIndex: Int
        let lineIndex: Int
        let text: String
        let confidence: Float
        /// Vision's normalized coordinate system, with origin at lower-left.
        let boundingBox: CGRect

        var id: String { "\(frameIndex)-\(lineIndex)" }
    }

    enum DeduplicationStatus: Equatable {
        case verified
        case needsReview
        case unavailable

        var description: String {
            switch self {
            case .verified: "已根据跨帧重叠去重"
            case .needsReview: "部分帧的重叠不确定，已保留原文供核对"
            case .unavailable: "未检测到可用于去重的 OCR 行"
            }
        }
    }

    struct Document {
        let text: String
        let rawLines: [OCRLine]
        let retainedLines: [OCRLine]
        let duplicateLineCount: Int
        let warnings: [String]
        let status: DeduplicationStatus
    }

    private struct OCRInput {
        let frameIndex: Int
        let image: CGImage
    }

    func recognize(
        frames: [MirroringScrollService.SequenceFrame]
    ) async throws -> Document {
        let inputs = frames.map { OCRInput(frameIndex: $0.index, image: $0.frame.cgImage) }
        guard !inputs.isEmpty else {
            return Document(
                text: "",
                rawLines: [],
                retainedLines: [],
                duplicateLineCount: 0,
                warnings: [],
                status: .unavailable
            )
        }

        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    continuation.resume(returning: try Self.recognizeSynchronously(inputs: inputs))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    nonisolated private static func recognizeSynchronously(inputs: [OCRInput]) throws -> Document {
        var linesByFrame: [[OCRLine]] = []
        for input in inputs {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            request.recognitionLanguages = ["zh-Hans", "en-US"]

            let handler = VNImageRequestHandler(cgImage: input.image, options: [:])
            try handler.perform([request])
            let lines = (request.results ?? [])
                .compactMap { observation -> OCRLine? in
                    guard let candidate = observation.topCandidates(1).first,
                          !candidate.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        return nil
                    }
                    return OCRLine(
                        frameIndex: input.frameIndex,
                        lineIndex: 0,
                        text: candidate.string,
                        confidence: candidate.confidence,
                        boundingBox: observation.boundingBox
                    )
                }
                .sorted(by: readingOrder)
                .enumerated()
                .map { offset, line in
                    OCRLine(
                        frameIndex: line.frameIndex,
                        lineIndex: offset,
                        text: line.text,
                        confidence: line.confidence,
                        boundingBox: line.boundingBox
                    )
                }
            linesByFrame.append(lines)
        }

        let rawLines = linesByFrame.flatMap { $0 }
        guard !rawLines.isEmpty else {
            return Document(
                text: "",
                rawLines: [],
                retainedLines: [],
                duplicateLineCount: 0,
                warnings: ["Vision 未能从采集画面识别出文字。"],
                status: .unavailable
            )
        }

        var retained = linesByFrame[0]
        var previousFrame = linesByFrame[0]
        var duplicateCount = 0
        var warnings: [String] = []
        var verifiedOverlapCount = 0

        for frameLines in linesByFrame.dropFirst() {
            guard !frameLines.isEmpty else {
                warnings.append("帧 \(previousFrame.first?.frameIndex ?? -1 + 1) 未识别到文字，已保留后续帧。")
                continue
            }

            if let overlap = reliableOverlap(previous: previousFrame, current: frameLines) {
                let retainedCurrent = frameLines.enumerated().compactMap { offset, line in
                    overlap.currentIndices.contains(offset) ? nil : line
                }
                retained.append(contentsOf: retainedCurrent)
                duplicateCount += overlap.currentIndices.count
                verifiedOverlapCount += 1
            } else {
                retained.append(contentsOf: frameLines)
                warnings.append("帧 \(frameLines[0].frameIndex + 1) 未找到可靠的文字重叠，已保留原文，可能包含重复或断层。")
            }
            previousFrame = frameLines
        }

        let status: DeduplicationStatus
        if verifiedOverlapCount == 0, linesByFrame.count > 1 {
            status = .needsReview
        } else if warnings.isEmpty {
            status = .verified
        } else {
            status = .needsReview
        }
        return Document(
            text: retained.map(\.text).joined(separator: "\n"),
            rawLines: rawLines,
            retainedLines: retained,
            duplicateLineCount: duplicateCount,
            warnings: warnings,
            status: status
        )
    }

    nonisolated private static func readingOrder(_ lhs: OCRLine, _ rhs: OCRLine) -> Bool {
        let verticalDelta = lhs.boundingBox.midY - rhs.boundingBox.midY
        if abs(verticalDelta) > 0.012 {
            return verticalDelta > 0
        }
        return lhs.boundingBox.minX < rhs.boundingBox.minX
    }

    private struct Overlap {
        let currentIndices: Set<Int>
    }

    /// Matches the bottom of one frame against the top of the next. At least two
    /// adjacent lines, or one unusually long line, must agree before any text is
    /// removed. This protects legitimate repeated JD sentences.
    nonisolated private static func reliableOverlap(previous: [OCRLine], current: [OCRLine]) -> Overlap? {
        let previousCandidates = Array(previous.suffix(14)).filter { $0.boundingBox.midY < 0.76 }
        let maxStart = min(8, max(current.count - 1, 0))
        for start in 0...maxStart {
            let available = current.count - start
            let maximumLength = min(previousCandidates.count, available, 10)
            guard maximumLength > 0 else { continue }
            for length in stride(from: maximumLength, through: 1, by: -1) {
                let priorSlice = Array(previousCandidates.suffix(length))
                let currentRange = start..<(start + length)
                let currentSlice = Array(current[currentRange])
                guard zip(priorSlice, currentSlice).allSatisfy({
                    normalized($0.text) == normalized($1.text)
                }) else { continue }

                let matchedCharacters = currentSlice.reduce(0) { $0 + normalized($1.text).count }
                guard length >= 2 || matchedCharacters >= 32 else { continue }
                return Overlap(currentIndices: Set(currentRange))
            }
        }
        return nil
    }

    nonisolated private static func normalized(_ text: String) -> String {
        text
            .precomposedStringWithCompatibilityMapping
            .lowercased()
            .components(separatedBy: .whitespacesAndNewlines)
            .joined()
    }
}
