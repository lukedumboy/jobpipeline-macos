import CoreGraphics
import Foundation

/// Pure image-only matcher shared by the capture app and offline verifier.
/// Positive displacement means content in the earlier image moved upward by
/// that many pixels in the later image after a downward page scroll.
enum MirroringFrameOverlapMatcher {
    struct Configuration {
        let topExclusion: Int
        let bottomExclusion: Int
        let minimumDisplacement: Int
        let maximumDisplacement: Int
    }

    struct Match {
        let displacement: Int
        let meanError: Double
        let matchingColumns: Int
        let evidenceSamples: Int
        /// Infinity means no alternative candidate passed every acceptance gate.
        let runnerUpGap: Double
    }

    enum Result {
        case success(Match)
        case failure(String)
    }

    static func match(previous: CGImage, current: CGImage, configuration: Configuration) -> Result {
        guard previous.width == current.width, previous.height == current.height else {
            return .failure("图片尺寸不同")
        }
        let width = previous.width
        let height = previous.height
        let top = configuration.topExclusion
        let contentBottom = height - configuration.bottomExclusion
        guard top >= 0, contentBottom - top >= 64 else {
            return .failure("排除固定顶部和底部后没有足够正文区域")
        }
        let minimum = max(configuration.minimumDisplacement, 1)
        let maximum = min(configuration.maximumDisplacement, contentBottom - top - 24)
        guard minimum <= maximum else { return .failure("正文区域不足以搜索重叠") }

        let prior = grayscale(previous, width: width, height: height)
        let next = grayscale(current, width: width, height: height)
        var candidates: [(Match, Double)] = []

        for displacement in minimum...maximum {
            let overlap = contentBottom - top - displacement
            guard overlap >= 24 else { continue }
            var validColumns = 0
            var allEvidence = 0
            var totalScore = 0.0

            for column in 0..<3 {
                let xStart = width / 16 + column * width / 3
                let xEnd = min(width - width / 16, (column + 1) * width / 3 - width / 24)
                var error = 0
                var matches = 0
                var evidence = 0
                for sample in 0..<120 {
                    let y = top + (sample * 2 + 1) * overlap / 240
                    for x in stride(from: xStart, to: xEnd, by: max(1, (xEnd - xStart) / 18)) {
                        let currentValue = Int(next[y * width + x])
                        let contrast = abs(currentValue - Int(next[y * width + min(x + 1, width - 1)]))
                            + abs(currentValue - Int(next[min(y + 1, contentBottom - 1) * width + x]))
                        guard contrast >= 12 else { continue }
                        let difference = abs(currentValue - Int(prior[(y + displacement) * width + x]))
                        error += difference
                        evidence += 1
                        if difference <= 24 { matches += 1 }
                    }
                }
                guard evidence >= 24 else { continue }
                let mean = Double(error) / Double(evidence)
                let fraction = Double(matches) / Double(evidence)
                if mean <= 24, fraction >= 0.78 { validColumns += 1 }
                allEvidence += evidence
                totalScore += mean
            }

            guard validColumns >= 2, allEvidence >= 72 else { continue }
            let score = totalScore / 3
            candidates.append((
                Match(
                    displacement: displacement,
                    meanError: score,
                    matchingColumns: validColumns,
                    evidenceSamples: allEvidence,
                    runnerUpGap: 0
                ),
                score
            ))
        }

        guard let best = candidates.min(by: { $0.1 < $1.1 }) else {
            return .failure("没有至少两个正文列同时确认同一重叠位移")
        }
        let runnerUp = candidates
            .filter { abs($0.0.displacement - best.0.displacement) >= 8 }
            .map(\.1)
            .min() ?? .infinity
        let gap = runnerUp - best.1
        guard gap >= 1.2 else {
            return .failure("多个位移候选得分过于接近，可能是重复文字或空白区域")
        }
        let accepted = Match(
            displacement: best.0.displacement,
            meanError: best.0.meanError,
            matchingColumns: best.0.matchingColumns,
            evidenceSamples: best.0.evidenceSamples,
            runnerUpGap: gap
        )
        return .success(accepted)
    }

    private static func grayscale(_ image: CGImage, width: Int, height: Int) -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: width * height)
        let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        )!
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return pixels
    }
}
