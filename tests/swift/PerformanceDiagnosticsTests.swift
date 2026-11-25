import XCTest
@testable import SmartScannerRules

final class PerformanceDiagnosticsTests: XCTestCase {
    func testReceiptAmountSuffixDoesNotBlockStationaryPhone() throws {
        let box = CGRect(x: 50, y: 5, width: 472, height: 109)
        let bounds = CGRect(x: 0, y: 0, width: 522, height: 130)
        for suffix in ["合计", "合计:12.50", " 实付￥9.90"] {
            let o = NumberParser.extract([ScanLine("13800138000" + suffix, confidence: 0.99, box: box)], lineBreaks: true, imageBounds: bounds, clippedBoxes: [box])
            XCTAssertEqual(o.candidates.map(\.value), ["13800138000"])
            XCTAssertEqual(o.candidates.first?.direct, false)
            let core = try ScanCore(settings: ScanSettings())
            for frame in 0..<3 {
                let t = Double(frame * 400)
                let event = core.consume(o, ticket: core.ticket(capturedMs: t), nowMs: t + 50)
                if frame < 2 { XCTAssertNil(event) }
                else { XCTAssertNotNil(event.flatMap { core.deliver($0.id) }) }
            }
        }
        for suffix in ["转", "转12", "未知", "*1234"] {
            let o = NumberParser.extract([ScanLine("13800138000" + suffix, confidence: 0.99, box: box)], imageBounds: bounds, clippedBoxes: [box])
            if suffix == "未知" { XCTAssertEqual(o.candidates.first?.value,"13800138000") } else { XCTAssertFalse(o.candidates.contains { $0.kind == .phone }) }
        }
        let left = CGRect(x: 0, y: 5, width: 522, height: 109)
        let o = NumberParser.extract([ScanLine("13800138000合计", confidence: 0.99, box: left)], imageBounds: bounds, clippedBoxes: [left])
        XCTAssertEqual(o.candidates.first?.direct, false)
    }

    func testPerformanceSummaryContainsCountsWithoutCandidateValues() throws {
        var settings = ScanSettings(); settings.kinds = [.phone]
        let core = try ScanCore(settings: settings)
        let candidate = ScanCandidate(kind: .phone, value: "13800138000", confidence: 0.8, direct: false)
        for time in [0.0, 200.0] {
            _ = core.consume(ScanObservation(candidates: [candidate]), ticket: core.ticket(capturedMs: time), nowMs: time + 50)
        }
        let summary = core.performanceMetrics
        let data = try JSONSerialization.data(withJSONObject: summary)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(candidate.value))
        XCTAssertEqual(summary["decision"] as? String, "waitingForConfirmations")
        XCTAssertEqual(summary["voteMax"] as? Int, 2)
    }

    func testStationaryFieldConfirmsBeforeAnySceneDeparture() throws {
        var settings = ScanSettings(); settings.kinds = [.phone]
        let core = try ScanCore(settings: settings)
        let box = CGRect(x: 10, y: 20, width: 150, height: 30)
        let candidate = ScanCandidate(kind: .phone, value: "13800138000", confidence: 0.8, direct: false, box: box)
        let field = ScanField(anchor: box, box: box, candidates: [candidate], baseHint: candidate.value, interior: true)
        let observation = ScanObservation(candidates: [candidate], fields: [field], imageBounds: CGRect(x: 0, y: 0, width: 300, height: 100))
        let scene = SceneFingerprint(values: Array(repeating: 0.5, count: 128))
        var event: ScanEvent?
        for time in [0.0, 200.0, 400.0] {
            event = core.consume(observation, ticket: core.ticket(capturedMs: time), nowMs: time + 50, scene: scene)
            if time < 400 { XCTAssertNil(event) }
        }
        XCTAssertNotNil(event)
        XCTAssertNotNil(event.flatMap { core.deliver($0.id) })
    }
}
