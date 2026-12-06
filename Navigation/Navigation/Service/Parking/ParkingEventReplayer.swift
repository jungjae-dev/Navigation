import Foundation
import simd

/// NDJSON 관측 로그 리플레이 (DR-003, 리플레이 계약).
/// codeObserved 스트림만으로 격자 추정을 재계산해 기록된 gridUpdated와 대조한다 —
/// 불일치 = 추정 로직 회귀. 관측 포함 규칙은 ParkingARViewModel.runEstimate와 동일해야 한다(계약).
struct ParkingEventReplayer {

    struct ReplayResult {
        var recomputedCount = 0
        var comparedCount = 0
        /// "라인 N: stage 기록=X 재계산=Y" 형식
        var mismatches: [String] = []
        var finalEstimate: GridEstimate?

        // MARK: - v3 지표 (spec 006 SC-101/103 게이트)
        /// 기기 포즈 이벤트 총수 — SC-101 가동률의 분모(세션 전체 기준).
        /// 추정이 있었던 순간으로 조건화하면 v2의 "0%"(세션 전체)와 비교할 수 없다 (PR#59 리뷰)
        var posesSeen = 0
        /// 그중 목표 추정이 존재해 화살표 판정이 가능했던 횟수
        var geometryEvaluated = 0
        /// 그중 FR-101 측방 각도 보장이 성립해 화살표를 표시했을 횟수
        var arrowShown = 0
        /// 화살표 표시 시 거리까지 보여줬을 횟수 (FR-106)
        var distanceShown = 0
        /// 화살표 표시 순간의 백분율 최대치 — 과신 회귀 감시 (SC-103)
        var maxPercentWhenShown = 0
        /// 화살표 표시 순간의 표시 거리 최대치(m)
        var maxDistanceWhenShown = 0.0
        /// 화살표 표시 순간의 관측 스팬 최소치(m) — 진단용
        var minSpanWhenShown = Double.infinity
        /// 화살표 표시 순간의 (표시 거리 / 관측 스팬) 최대 비율 — **같은 프레임 안에서** 계산.
        /// 최대거리와 최소스팬을 프레임을 넘나들며 비교하면 실제 위반이 없어도 초과로 보인다
        var maxDistanceSpanRatio = 0.0
        /// SC-104 자기불안정성 — 연속 재계산 간 목표 점추정의 최대 한-스텝 이동(m)과 누적 이동(m).
        /// 설계 개정 v2가 도착 오차 대신 주 지표로 세운 값 — 261205 세션1의 27m 점프를 이 지표가 잡는다
        var maxTargetJump = 0.0
        var targetPathLength = 0.0
        /// 최대 점프가 난 이벤트 시각(s)과 직전·직후 채택 관측 수 — 진단용
        var maxTargetJumpAt = 0.0
        var maxTargetJumpObs = (from: 0, to: 0)

        /// 포즈마다의 게이트 입력 — 규칙 후보를 같은 리플레이로 비교하기 위한 기록 (261206 분석)
        var arrowSamples: [ArrowSample] = []
        /// 도착 인식으로 끝난 세션의 마지막 기기 위치 — 화살표 정오 판정의 근사 정답.
        /// 기둥을 읽은 거리만큼(수 m) 오차가 있으므로 가까운 표본은 판정에서 뺀다(ArrowSample.bearingError)
        var arrivalPosition: SIMD2<Double>?

        var isConsistent: Bool { mismatches.isEmpty }
        /// SC-101 화살표 가동률 — 세션 전체(포즈 이벤트) 기준
        var arrowAvailability: Double {
            posesSeen == 0 ? 0 : Double(arrowShown) / Double(posesSeen)
        }
        /// 추정이 있었던 순간만의 가동률 — 진단용 보조 지표(기준선 비교에는 쓰지 않는다)
        var arrowAvailabilityWhenEstimating: Double {
            geometryEvaluated == 0 ? 0 : Double(arrowShown) / Double(geometryEvaluated)
        }
    }

    struct ArrowSample {
        let time: Double
        let device: SIMD2<Double>
        let target: SIMD2<Double>
        /// FR-101 각도 보장(asin(U/d) ≤ 30°)만 본 결과 — 스팬 규칙과 분리
        let angleOK: Bool
        /// 표시 거리 / 관측 스팬
        let spanRatio: Double
        /// G1 외삽 레버 √(aᵀM⁻¹a) — 1D·2D 적합이 아니면 nil
        let lever: Double?
        /// 현행 규칙으로 실제 표시했는가
        let shown: Bool

        /// 정답 근사 대비 화살표 방위 오차(rad). 정답과 가까우면 nil —
        /// 도착 순간 기기 위치는 목표 기둥에서 수 m 떨어져 있고 성공 세션의 추정 오차도 6~10m라,
        /// 20m 안쪽에서는 30° 초과가 "다가갈수록 각이 벌어지는" 기하 착시로 쏟아진다(261206 분석: 10m 기준 시 성공 세션 0801 7/12 오답)
        func bearingError(truth: SIMD2<Double>, minimumDistance: Double = 20) -> Double? {
            let toTruth = truth - device
            let toTarget = target - device
            guard simd_length(toTruth) >= minimumDistance, simd_length(toTarget) > 1e-6 else { return nil }
            let cross = toTruth.x * toTarget.y - toTruth.y * toTarget.x
            return abs(atan2(cross, simd_dot(toTruth, toTarget)))
        }
    }

    enum ReplayError: Error {
        case unreadable
        case missingSessionStart
    }

    static func replay(fileURL: URL) throws -> ReplayResult {
        guard let content = try? String(contentsOf: fileURL, encoding: .utf8) else {
            throw ReplayError.unreadable
        }
        return try replay(ndjson: content)
    }

    static func replay(ndjson: String) throws -> ReplayResult {
        var estimator = GridEstimator()
        // VM.Observation 패리티 — 같은 SignInstanceSet 타입을 쓴다 (FR-107)
        var observations: [String: (parsed: ParsedCode, hits: Int, signs: SignInstanceSet)] = [:]
        var targetParsed: ParsedCode?
        // VM 패리티(FR-117): 범위 밖 형식이면 화살표를 평가하지 않는다. 형식 미기록(구 로그)은 지원으로 본다
        var supportsDirection = true
        var neighborRaws: Set<String> = []
        var sawSessionStart = false
        var lastRecomputed: GridEstimate?
        var result = ReplayResult()
        // VM 패리티: 화살표 표시 판정에는 기기 포즈가 필요하다 (FR-101)
        var devicePosition: SIMD2<Double>?
        var deviceForward: SIMD2<Double>?

        for (index, line) in ndjson.split(separator: "\n").enumerated() {
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let event = object["e"] as? String else { continue }

            switch event {
            case "sessionStart":
                sawSessionStart = true
                if let target = object["target"] as? [String: Any],
                   let raw = target["raw"] as? String {
                    targetParsed = PillarCodeParser.parse(raw)
                    if let skeleton = target["skeleton"] as? String {
                        supportsDirection = PillarCodeParser.supportsDirectionalGuidance(skeleton: skeleton)
                    }
                }
                // VM 패리티: 인접 목격 신뢰도 부스트(FR-013a) 재현용 (PR#49 리뷰 — 미파싱으로 confidence 경로 불일치)
                if let neighbors = object["neighbors"] as? [String] {
                    neighborRaws = Set(neighbors.map { PillarCodeParser.normalized($0) })
                }

            case "codeObserved":
                guard let raw = object["raw"] as? String,
                      let hit = object["hit"] as? Int,
                      let parsed = PillarCodeParser.parse(raw) else { continue }
                let eventTime = (object["t"] as? Double) ?? 0
                let position: simd_float3? = (object["pos"] as? [Double]).flatMap { pos in
                    pos.count == 3 ? simd_float3(Float(pos[0]), Float(pos[1]), Float(pos[2])) : nil
                }
                // VM.upsertObservation 패리티: 좌표를 표지판 인스턴스로 분리 수용 (FR-107)
                var signs = observations[raw]?.signs ?? SignInstanceSet()
                if let position {
                    signs.add(position: SIMD2(Double(position.x), Double(position.z)), at: eventTime)
                }
                observations[raw] = (parsed, hit, signs)

                // VM 패리티: 인접 목격 → 신뢰도 부스트, estimate 호출 이전에 (VM handleFindRecognition과 동일 순서)
                if neighborRaws.contains(parsed.raw) {
                    estimator.markNeighborSighted()
                }

                // VM.runEstimate와 동일한 포함 규칙:
                // 확정(hit≥2) + 채택 인스턴스 보유 + 격자 사용 가능 + 잘림 의심(진접두사) 제외.
                // 다중 표지판은 제외가 아니라 인스턴스 후보로 넘긴다 (FR-107)
                let confirmedRaws = Set(
                    observations.values.filter { $0.hits >= ParkingTuning.confirmHits }.map(\.parsed.raw)
                )
                let candidates = observations.values
                    .filter { $0.hits >= ParkingTuning.confirmHits }
                    .filter { entry in
                        !confirmedRaws.contains { other in
                            other != entry.parsed.raw && other.hasPrefix(entry.parsed.raw)
                        }
                    }
                    .compactMap { entry -> GridEstimator.GridCandidate? in
                        guard entry.parsed.isGridUsable, !entry.signs.accepted.isEmpty else { return nil }
                        return GridEstimator.GridCandidate(
                            codeRaw: entry.parsed.raw,
                            zoneIndex: entry.parsed.zoneIndex,
                            numberValue: entry.parsed.numberValue,
                            instances: entry.signs.accepted
                        )
                    }
                // VM 패리티: 위치 있는 관측이 0개여도 추정 실행 (→ searching 기록됨)
                let previousTarget = lastRecomputed?.targetPosition
                let previousCount = lastRecomputed?.observationCount ?? 0
                lastRecomputed = estimator.estimate(
                    candidates: candidates,
                    targetZoneIndex: targetParsed?.zoneIndex,
                    targetNumber: targetParsed?.numberValue,
                    nowSeconds: eventTime,
                    devicePosition: devicePosition   // VM 패리티 — 동점 조합의 기기 근접 규칙
                )
                result.recomputedCount += 1
                if let previousTarget, let currentTarget = lastRecomputed?.targetPosition {
                    let jump = simd_distance(previousTarget, currentTarget)
                    if jump > result.maxTargetJump {
                        result.maxTargetJump = jump
                        result.maxTargetJumpAt = eventTime
                        result.maxTargetJumpObs = (previousCount, lastRecomputed?.observationCount ?? 0)
                    }
                    result.targetPathLength += jump
                }

            case "gridUpdated":
                guard let recordedStage = object["stage"] as? String else { continue }
                result.comparedCount += 1
                let recomputedStage = lastRecomputed.map { String(describing: $0.stage) } ?? "nil"
                if recomputedStage != recordedStage {
                    result.mismatches.append(
                        "line \(index + 1): stage 기록=\(recordedStage) 재계산=\(recomputedStage)"
                    )
                }
                if let recordedTarget = object["targetEst"] as? [Double], recordedTarget.count == 2,
                   let recomputedTarget = lastRecomputed?.targetPosition {
                    let distance = simd_length(SIMD2(recordedTarget[0], recordedTarget[1]) - recomputedTarget)
                    if distance > 0.05 {
                        result.mismatches.append(
                            "line \(index + 1): targetEst 오차 \(String(format: "%.3f", distance))m"
                        )
                    }
                }
                // confidence·lever 비교 (PR#49 리뷰 — 260801 과신 버그 부류의 회귀를 잡기 위한 필수 비교)
                if let recordedConfidence = object["confidence"] as? Int,
                   let recomputed = lastRecomputed,
                   recomputed.confidence.rawValue != recordedConfidence {
                    result.mismatches.append(
                        "line \(index + 1): confidence 기록=\(recordedConfidence) 재계산=\(recomputed.confidence.rawValue)"
                    )
                }
                if let recordedLever = object["lever"] as? Double,
                   let recomputedLever = lastRecomputed?.extrapolationLever,
                   abs(recordedLever - recomputedLever) > 0.05 {
                    result.mismatches.append(
                        "line \(index + 1): lever 기록=\(String(format: "%.2f", recordedLever)) 재계산=\(String(format: "%.2f", recomputedLever))"
                    )
                }
                // v3 백분율 — 구 로그에는 없는 필드라 있을 때만 비교 (FR-116 패리티, 하위 호환)
                if let recordedPercent = object["conf%"] as? Int,
                   let recomputed = lastRecomputed,
                   recomputed.confidencePercent != recordedPercent {
                    result.mismatches.append(
                        "line \(index + 1): conf% 기록=\(recordedPercent) 재계산=\(recomputed.confidencePercent)"
                    )
                }

            case "devicePose":
                if let pos = object["pos"] as? [Double], pos.count == 3 {
                    devicePosition = SIMD2(pos[0], pos[2])
                }
                if let heading = object["heading"] as? [Double], heading.count == 2 {
                    let vector = SIMD2(heading[0], heading[1])
                    if simd_length(vector) > 1e-6 { deviceForward = simd_normalize(vector) }
                }
                // 포즈 갱신 시점마다 화살표 표시 여부를 재평가 — VM.updateDevicePose와 같은 주기 (PR#49 M5)
                result.posesSeen += 1
                if supportsDirection, let estimate = lastRecomputed, let target = estimate.targetPosition,
                   let position = devicePosition, let forward = deviceForward {
                    let geometry = GuidanceGeometry.evaluate(
                        target: target, uncertainty: estimate.uncertainty,
                        devicePosition: position, deviceForward: forward,
                        observationSpan: estimate.observationSpan,
                        confidencePercent: estimate.confidencePercent
                    )
                    result.geometryEvaluated += 1
                    result.arrowSamples.append(ArrowSample(
                        time: (object["t"] as? Double) ?? 0,
                        device: position, target: target,
                        angleOK: geometry.guaranteeAngle <= ParkingTuning.guaranteeMaxAngle,
                        spanRatio: estimate.observationSpan > 0 ? geometry.distance / estimate.observationSpan : .infinity,
                        lever: estimate.extrapolationLever,
                        shown: geometry.isDirectionGuaranteed
                    ))
                    if geometry.isDirectionGuaranteed {
                        result.arrowShown += 1
                        result.maxPercentWhenShown = max(result.maxPercentWhenShown, geometry.displayPercent)
                        result.maxDistanceWhenShown = max(result.maxDistanceWhenShown, geometry.distance)
                        result.minSpanWhenShown = min(result.minSpanWhenShown, estimate.observationSpan)
                        if estimate.observationSpan > 0 {
                            result.maxDistanceSpanRatio = max(result.maxDistanceSpanRatio,
                                                              geometry.distance / estimate.observationSpan)
                        }
                        if geometry.isDistanceDisplayable { result.distanceShown += 1 }
                    }
                }

            case "sessionEnd":
                if (object["by"] as? String) == "target-recognition" {
                    result.arrivalPosition = devicePosition
                }

            case "observationsInvalidated":
                // VM.invalidateObservations 패리티 — 중단 시점의 관측·추정 상태 리셋 (PR#49 리뷰 L8)
                observations.removeAll()
                estimator.reset()
                lastRecomputed = nil

            default:
                break
            }
        }

        guard sawSessionStart else { throw ReplayError.missingSessionStart }
        result.finalEstimate = lastRecomputed
        return result
    }
}
