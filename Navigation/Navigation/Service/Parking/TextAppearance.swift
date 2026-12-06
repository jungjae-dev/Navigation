import Foundation
import CoreVideo
import CoreGraphics
import simd

/// 인식된 글자 상자의 외관 — 층 표지와 기둥 번호를 가를 단서 (#66, FR-118 후속).
/// 지금은 **기록 전용**이다. 판정(#71)에 쓰기 전에 현장 로그로 두 집단이 실제로 갈리는지 확인한다.
///
/// 글자/배경 분리: 상자 안 표본을 밝기 중간값으로 두 무리로 나누고 면적이 작은 쪽을 글자로 본다 —
/// 표지판 글자 획은 바탕보다 면적이 작다. 밝기 대비가 너무 작으면(그림자·흐림) 판단하지 않는다.
nonisolated struct TextAppearance: Equatable, Sendable, Codable {
    /// 글자색·배경색 RGB(0~255)
    let foreground: [Int]
    let background: [Int]
    /// 세로 화면 기준 정규 상자 크기(0~1) — 층 표지는 보통 글자가 크다
    let boxWidth: Double
    let boxHeight: Double

    /// 밝기 대비가 이보다 작으면 글자/배경을 가를 수 없다고 본다 (Y 0~255)
    static let minimumContrast = 25.0

    /// 표본(YCbCr, full range)에서 외관을 유도한다 — 순수 함수(테스트 대상)
    static func from(samples: [SIMD3<Double>], boxWidth: Double, boxHeight: Double) -> TextAppearance? {
        guard samples.count >= 8 else { return nil }
        let lumas = samples.map(\.x)
        guard let low = lumas.min(), let high = lumas.max(), high - low >= minimumContrast else { return nil }
        let threshold = (low + high) / 2
        let bright = samples.filter { $0.x >= threshold }
        let dark = samples.filter { $0.x < threshold }
        guard !bright.isEmpty, !dark.isEmpty else { return nil }
        let (text, ground) = bright.count < dark.count ? (bright, dark) : (dark, bright)
        return TextAppearance(
            foreground: rgb(mean(text)),
            background: rgb(mean(ground)),
            boxWidth: (boxWidth * 1000).rounded() / 1000,
            boxHeight: (boxHeight * 1000).rounded() / 1000
        )
    }

    /// ARKit capturedImage(420YpCbCr8BiPlanarFullRange)에서 Vision 상자 안을 격자 표본 추출.
    /// Vision 상자는 .right 회전된 세로 이미지 기준(원점 좌하단) — ParkingARViewController의 역변환과 같은 식
    static func sample(pixelBuffer: CVPixelBuffer, visionBox: CGRect) -> TextAppearance? {
        guard CVPixelBufferGetPlaneCount(pixelBuffer) == 2 else { return nil }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0),
              let cBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1) else { return nil }

        let width = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        let cStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
        let yPlane = yBase.assumingMemoryBound(to: UInt8.self)
        let cPlane = cBase.assumingMemoryBound(to: UInt8.self)

        // 세로 Vision 좌표 → 원본(가로) 이미지 정규 좌표(원점 좌상단)
        let minX = 1 - visionBox.maxY, maxX = 1 - visionBox.minY
        let minY = 1 - visionBox.maxX, maxY = 1 - visionBox.minX
        let columns = 24, rows = 10
        var samples: [SIMD3<Double>] = []
        samples.reserveCapacity(columns * rows)
        for row in 0..<rows {
            for column in 0..<columns {
                let nx = minX + (maxX - minX) * (Double(column) + 0.5) / Double(columns)
                let ny = minY + (maxY - minY) * (Double(row) + 0.5) / Double(rows)
                let px = min(max(Int(nx * Double(width)), 0), width - 1)
                let py = min(max(Int(ny * Double(height)), 0), height - 1)
                let luma = Double(yPlane[py * yStride + px])
                let chromaIndex = (py / 2) * cStride + (px / 2) * 2
                samples.append(SIMD3(luma, Double(cPlane[chromaIndex]), Double(cPlane[chromaIndex + 1])))
            }
        }
        return from(samples: samples, boxWidth: visionBox.width, boxHeight: visionBox.height)
    }

    private static func mean(_ values: [SIMD3<Double>]) -> SIMD3<Double> {
        values.reduce(SIMD3<Double>.zero, +) / Double(values.count)
    }

    /// BT.601 full range YCbCr → RGB
    private static func rgb(_ ycc: SIMD3<Double>) -> [Int] {
        let y = ycc.x, cb = ycc.y - 128, cr = ycc.z - 128
        let channels = [y + 1.402 * cr, y - 0.344136 * cb - 0.714136 * cr, y + 1.772 * cb]
        return channels.map { Int(min(max($0, 0), 255).rounded()) }
    }
}

/// 같은 화면에서 함께 읽힌 층 표지 단서 (#66). 번호판·안내문 같은 다른 글자는 남기지 않는다(프라이버시)
nonisolated enum FloorCue {

    struct Cue: Equatable, Sendable {
        let text: String
        /// 인식 상자 중심끼리 상자 높이 3배 이내 — 같은 표지판 위의 글자일 가능성
        let isNear: Bool
    }

    static func isCue(_ text: String) -> Bool {
        let upper = text.uppercased().replacingOccurrences(of: " ", with: "")
        if upper.contains("층") || upper.contains("지하") || upper.contains("출구")
            || upper.contains("엘리베이터") || upper.contains("EXIT") || upper.contains("EV") {
            return true
        }
        return upper.wholeMatch(of: /B\d{1,2}F?/) != nil || upper.wholeMatch(of: /\d{1,2}F/) != nil
    }

    /// index번째 인식 기준으로 같은 프레임의 다른 단서 글자를 모은다
    static func cues(for index: Int, texts: [String], boxes: [CGRect]) -> [Cue] {
        guard texts.indices.contains(index), texts.count == boxes.count else { return [] }
        let own = boxes[index]
        let reach = max(own.height, own.width / 4) * 3
        return texts.indices.compactMap { other in
            guard other != index, isCue(texts[other]) else { return nil }
            let distance = hypot(boxes[other].midX - own.midX, boxes[other].midY - own.midY)
            return Cue(text: String(texts[other].prefix(20)), isNear: distance <= reach)
        }
    }
}
