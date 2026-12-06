import Testing
import Foundation
import simd
import CoreGraphics
@testable import Navigation

/// 글자 외관·층 표지 단서 (#66) — 기록 전용 값이 의도대로 유도되는지
struct TextAppearanceTests {

    /// YCbCr full range 표본 — 무채색은 Cb=Cr=128
    private func gray(_ luma: Double) -> SIMD3<Double> { SIMD3(luma, 128, 128) }

    @Test func darkTextOnBrightBackground() throws {
        // 바탕(밝음) 70%, 글자(어두움) 30% — 면적이 작은 쪽이 글자
        let samples = Array(repeating: gray(220), count: 70) + Array(repeating: gray(30), count: 30)
        let look = try #require(TextAppearance.from(samples: samples, boxWidth: 0.1, boxHeight: 0.05))
        #expect(look.foreground == [30, 30, 30])
        #expect(look.background == [220, 220, 220])
        #expect(look.boxHeight == 0.05)
    }

    @Test func brightTextOnDarkBackground() throws {
        let samples = Array(repeating: gray(20), count: 80) + Array(repeating: gray(240), count: 20)
        let look = try #require(TextAppearance.from(samples: samples, boxWidth: 0.1, boxHeight: 0.05))
        #expect(look.foreground == [240, 240, 240])
        #expect(look.background == [20, 20, 20])
    }

    @Test func colorIsRecoveredFromChroma() throws {
        // 노란 바탕(Y≈210, Cb 낮음, Cr 약간 높음)에 검정 글자
        let yellow = SIMD3<Double>(210, 40, 146)
        let samples = Array(repeating: yellow, count: 60) + Array(repeating: gray(25), count: 40)
        let look = try #require(TextAppearance.from(samples: samples, boxWidth: 0.1, boxHeight: 0.05))
        #expect(look.background[0] > 200 && look.background[1] > 180 && look.background[2] < 80,
                "노랑 바탕: \(look.background)")
    }

    @Test func lowContrastIsNotJudged() {
        let samples = Array(repeating: gray(120), count: 50) + Array(repeating: gray(130), count: 50)
        #expect(TextAppearance.from(samples: samples, boxWidth: 0.1, boxHeight: 0.05) == nil)
    }

    @Test func appearanceRoundTripsThroughRecord() {
        let record = ParkingSessionRecord(targetCodeRaw: "B3", floorToken: "B3", floorSource: .code,
                                          zoneToken: "B", numberValue: 3, templateSkeleton: "ZN")
        #expect(record.targetAppearance == nil)
        let look = TextAppearance(foreground: [10, 20, 30], background: [200, 200, 0], boxWidth: 0.1, boxHeight: 0.04)
        record.targetAppearance = look
        #expect(record.targetAppearance == look)
    }

    // MARK: - 층 표지 단서

    @Test func floorCueRecognizesFloorSignTextOnly() {
        for text in ["지하 3층", "B3F", "B3", "3F", "출구", "EXIT", "EV"] {
            #expect(FloorCue.isCue(text), "\(text)")
        }
        // 번호판·안내문·기둥 코드는 남기지 않는다
        for text in ["12가3456", "보행주의", "C4", "B3-A-12", "CAUTION"] {
            #expect(!FloorCue.isCue(text), "\(text)")
        }
    }

    @Test func cuesExcludeSelfAndMarkNearness() {
        let texts = ["B3", "지하 3층", "12가3456", "출구"]
        let boxes = [
            CGRect(x: 0.40, y: 0.40, width: 0.10, height: 0.05),
            CGRect(x: 0.40, y: 0.48, width: 0.20, height: 0.05),   // 바로 위 — 같은 표지판
            CGRect(x: 0.10, y: 0.10, width: 0.20, height: 0.05),
            CGRect(x: 0.90, y: 0.90, width: 0.05, height: 0.05),   // 먼 곳
        ]
        let cues = FloorCue.cues(for: 0, texts: texts, boxes: boxes)
        #expect(cues.map(\.text) == ["지하 3층", "출구"])
        #expect(cues.first?.isNear == true)
        #expect(cues.last?.isNear == false)
    }
}
