import XCTest
@testable import SmartScannerRules

final class OrderPairingTests: XCTestCase {
    private let numberBox = CGRect(x: 40, y: 20, width: 160, height: 28)
    private let codeBox = CGRect(x: -10, y: -200, width: 240, height: 48)

    func testMixedUniqueSpatialMatchWithUnrelatedCodes() throws {
        var settings = ScanSettings()
        settings.kinds = [.barcode, .phone, .privacy]
        settings.requiresOrderNumber = true
        settings.minimumConfirmations = 2
        settings.barcodeFormats = ["CODE_128"]
        let core = try ScanCore(settings: settings)
        func code(_ value: String, _ box: CGRect, _ format: String = "CODE_128") -> ScanCandidate {
            ScanCandidate(kind: .barcode, value: value, confidence: 1, direct: false, box: box, barcodeFormat: format)
        }
        let contact = ScanCandidate(kind: .privacy, value: "138****1234", confidence: 1, direct: false, box: numberBox)
        let near = code("0a_1", codeBox)
        let far = code("B", codeBox.offsetBy(dx: 500, dy: 0))
        let ignored = code("C", codeBox, "EAN_13")
        let o = ScanObservation(candidates: [far, contact, near, ignored, near])
        XCTAssertNil(core.consume(o, ticket: core.ticket(capturedMs: 0), nowMs: 20))
        let trace = core.pairDiagnostics(o)
        XCTAssertTrue(JSONSerialization.isValidJSONObject(trace))
        XCTAssertEqual(trace["pairing"] as? String, "uniqueSpatialMatch")
        XCTAssertEqual(trace["matchingOrders"] as? Int, 1)
        let rows = try XCTUnwrap(trace["candidates"] as? [[String: Any]])
        XCTAssertEqual(rows[3]["filter"] as? String, "format")
        XCTAssertEqual(rows[2]["votes"] as? Int, 1)
        XCTAssertEqual(rows[2]["matches"] as? [String], [contact.value])
        XCTAssertFalse(String(describing: core.performanceMetrics).contains(contact.value))
        let event = try XCTUnwrap(core.consume(ScanObservation(candidates: [near, far, contact]),
                                               ticket: core.ticket(capturedMs: 200), nowMs: 220))
        XCTAssertEqual(event.candidates.map(\.value), [contact.value, near.value])
        let unknown = ScanObservation(candidates: [near, contact, code("B", .zero)])
        XCTAssertNil(core.consume(unknown, ticket: core.ticket(capturedMs: 400), nowMs: 420))
        XCTAssertNil(core.deliver(event.id))
        XCTAssertEqual(core.pairDiagnostics(unknown)["pairing"] as? String, "unknownPosition")
        XCTAssertNil(core.consume(o, ticket: core.ticket(capturedMs: 600), nowMs: 620))
    }

    func testIndependentOrderVotesRequireCurrentPair() throws {
        var settings = ScanSettings()
        settings.kinds = [.barcode, .phone]
        settings.requiresOrderNumber = true
        settings.confirmations[.barcode] = 3
        let core = try ScanCore(settings: settings)
        let a = ScanCandidate(kind: .barcode, value: "A", confidence: 1, direct: false, box: codeBox)
        let b = ScanCandidate(kind: .barcode, value: "B", confidence: 1, direct: false, box: codeBox.offsetBy(dx: 700, dy: 0))
        let contact = ScanCandidate(kind: .phone, value: "13800138000", confidence: 0.99, direct: true, box: numberBox)
        func frame(_ time: Double, _ items: [ScanCandidate]) -> ScanEvent? {
            core.consume(ScanObservation(candidates: items), ticket: core.ticket(capturedMs: time), nowMs: time + 10)
        }
        XCTAssertNil(frame(0, [a, b, a]))
        XCTAssertNil(frame(200, [b, a]))
        XCTAssertEqual(frame(400, [contact, a, b])?.hits, 1)
        core.invalidate(resetDelivered: true)
        XCTAssertNil(frame(600, [a, a, contact]))
        XCTAssertNil(frame(800, [a, contact]))
        XCTAssertNotNil(frame(1000, [a, contact]))
    }

    func testInterleavedVotesRequireTheSameOrderInTheLastFrame() throws {
        var settings = ScanSettings()
        settings.kinds = [.barcode, .privacy]
        settings.requiresOrderNumber = true
        settings.confirmations[.barcode] = 2
        let number = ScanCandidate(kind: .privacy, value: "138****8000", confidence: 1, direct: false, box: numberBox)
        let a = ScanCandidate(kind: .barcode, value: "A", confidence: 1, direct: false, box: codeBox)
        for value in ["A", "B"] {
            let core = try ScanCore(settings: settings)
            let last = ScanCandidate(kind: .barcode, value: value, confidence: 1, direct: false, box: codeBox)
            for (i, items) in [[a], [number], [number], [number, last]].enumerated() {
                let ms = Double(i) * 200
                let event = core.consume(ScanObservation(candidates: items), ticket: core.ticket(capturedMs: ms), nowMs: ms + 20)
                XCTAssertEqual(event != nil, i == 3 && value == "A")
            }
        }
    }

    func testContactFirstVotesExpireOrResetBeforePairing() throws {
        var settings = ScanSettings()
        settings.kinds = [.barcode, .privacy]
        settings.requiresOrderNumber = true
        let a = ScanCandidate(kind: .barcode, value: "A", confidence: 1, direct: false, box: codeBox)
        for mode in ["stable", "scene", "timeout", "move", "reset"] {
            let core = try ScanCore(settings: settings)
            func frame(_ time: Double, _ hasCode: Bool) -> ScanEvent? {
                let box = hasCode && mode == "move" ? numberBox.offsetBy(dx: 90, dy: 0) : numberBox
                let o = NumberParser.extract([ScanLine("138****8000", confidence: 0.96, box: box)])
                let input = ScanObservation(candidates: o.candidates + (hasCode ? [a] : []),
                                            sceneChanged: hasCode && mode == "scene", fields: o.fields)
                return core.consume(input, ticket: core.ticket(capturedMs: time), nowMs: time + 20)
            }
            XCTAssertNil(frame(0, false))
            XCTAssertNil(frame(200, false))
            if mode == "reset" { core.invalidate(resetDelivered: true) }
            XCTAssertEqual(frame(mode == "timeout" ? 1600 : 400, true) != nil, mode == "stable", mode)
        }
    }

    func testIdenticalPayloadVotesOnceRegardlessOfSymbology() throws {
        let a = ScanCandidate(kind: .barcode, value: "00a-7", confidence: 1, direct: false, box: codeBox, barcodeFormat: "CODE_128")
        let qr = ScanCandidate(kind: .qrcode, value: a.value, confidence: 1, direct: false, box: numberBox, barcodeFormat: "QR_CODE")
        for orderOnly in [true, false] {
            var settings = ScanSettings()
            settings.kinds = orderOnly ? [.barcode] : [.barcode, .qrcode]
            settings.requiresOrderNumber = orderOnly
            let core = try ScanCore(settings: settings)
            let codes = orderOnly ? [a, a, a] : [qr, qr, a]
            let event = try XCTUnwrap(core.consume(ScanObservation(candidates: codes), ticket: core.ticket(capturedMs: 0), nowMs: 10))
            XCTAssertEqual(core.deliver(event.id)?.candidates.map(\.value), ["00a-7"])
            XCTAssertEqual(event.hits, 1)
            XCTAssertEqual(event.candidates.first?.kind, .barcode)
            XCTAssertNil(core.consume(ScanObservation(candidates: Array(codes.reversed())), ticket: core.ticket(capturedMs: 200), nowMs: 210))
            for other in ["00A-7","a-7","00a7","00a-7 "] {
                let b = ScanCandidate(kind: .barcode, value: other, confidence: 1, direct: false, box: numberBox)
                XCTAssertNil(try ScanCore.recognizeStill(ScanObservation(candidates: [a,a,b]), settings: settings))
            }
        }
        var settings = ScanSettings()
        settings.kinds = [.barcode]
        settings.requiresOrderNumber = true
        settings.confirmations[.barcode] = 2
        let core = try ScanCore(settings: settings)
        let repeats = ScanObservation(candidates: [a,a,a])
        XCTAssertNil(core.consume(repeats, ticket: core.ticket(capturedMs: 0), nowMs: 10))
        XCTAssertEqual(core.consume(repeats, ticket: core.ticket(capturedMs: 200), nowMs: 210)?.hits, 2)
    }

    func testRepeatedOrderUsesAnyValidPositionAndPreservesContactVotes() throws {
        var settings = ScanSettings()
        settings.kinds = [.barcode, .privacy, .phone]
        settings.requiresOrderNumber = true
        let core = try ScanCore(settings: settings)
        let good = ScanCandidate(kind: .barcode, value: "A", confidence: 0.95, direct: false, box: codeBox, barcodeFormat: "CODE_128")
        let far = ScanCandidate(kind: .barcode, value: "A", confidence: 1, direct: false, box: codeBox.offsetBy(dx: 600, dy: 0), barcodeFormat: "CODE_39")
        let b = ScanCandidate(kind: .barcode, value: "B", confidence: 1, direct: false, box: codeBox)
        let contact = ScanCandidate(kind: .privacy, value: "138****8000", confidence: 1, direct: false, box: numberBox)
        func frame(_ time: Double, _ candidates: [ScanCandidate]) -> ScanEvent? {
            core.consume(ScanObservation(candidates: candidates), ticket: core.ticket(capturedMs: time), nowMs: time+10)
        }
        XCTAssertNil(frame(0, [far, good]))
        XCTAssertNil(frame(200, [good, contact]))
        XCTAssertNil(frame(400, [far, contact, good]))
        let result = try XCTUnwrap(frame(600, [good, far, contact]))
        XCTAssertEqual(result.candidates.map(\.value), [contact.value,"A"])
        XCTAssertEqual(result.candidates.last?.box, codeBox)
        XCTAssertNil(frame(800, [good, far, b, contact]))
        XCTAssertNil(core.deliver(result.id))
        XCTAssertEqual(core.candidateCount, 0)
        XCTAssertNil(frame(1000, [far, far, contact]))
        XCTAssertEqual(core.processingLimited, "multipleTargets")
        XCTAssertNil(frame(1200, [good, far, contact]))
    }

    func testDisabledVirtualRowDoesNotBlockIndependentPrivacyVotes() throws {
        var settings = ScanSettings()
        settings.kinds = [.barcode, .phone, .privacy]
        settings.requiresOrderNumber = true
        let core = try ScanCore(settings: settings)
        let code = ScanCandidate(kind: .barcode, value: "SS001", confidence: 1, direct: false, box: codeBox)
        let upper = ScanLine("13800138000转1234", confidence: 1, box: numberBox)
        let lower = numberBox.offsetBy(dx: 35, dy: 50)
        for (i, mask) in ["水冰水水水水水", "水水水水水水水", "冰冰水水水水*"].enumerated() {
            let o = NumberParser.extract([upper, ScanLine(mask+"8000", confidence: 0.7, box: lower)],
                                         lineBreaks: true, imageBounds: CGRect(x: 0, y: 0, width: 300, height: 150))
            let input = ScanObservation(candidates: o.candidates + [code], fields: o.fields,
                                        sourceLines: o.sourceLines, imageBounds: o.imageBounds)
            let time = Double(i) * 1250
            let ticket = core.ticket(capturedMs: time)
            core.observeRisks(input, ticket: ticket, nowMs: time + 1190)
            let event = core.consume(input, ticket: ticket, nowMs: time + 1220)
            if i < 2 { XCTAssertNil(event); continue }
            let result = try XCTUnwrap(core.deliver(try XCTUnwrap(event).id))
            XCTAssertEqual(result.candidates.map(\.value), ["1******8000", "SS001"])
            XCTAssertEqual(result.candidates.first?.box, lower)
        }
    }

    func testEnabledContactPriorityAndMixedMaskBoundaries() {
        let upper = ScanLine("13800138000转1234", confidence: 1, box: numberBox)
        let lower = numberBox.offsetBy(dx: 35, dy: 50)
        func values(_ text: String, kinds: Set<ScanKind>, first: ScanLine) -> [String] {
            let parsed = NumberParser.extract([first, ScanLine(text, confidence: 0.7, box: lower)], lineBreaks: true)
            return NumberParser.recoveringPrivacy(parsed, kinds: kinds).candidates
                .filter { kinds.contains($0.kind) }.map(\.value)
        }
        for mask in ["水衣*米水水*8000", "水衣水米水水*8000"] {
            XCTAssertEqual(values(mask, kinds: [.phone,.privacy], first: upper), ["1******8000"])
            XCTAssertEqual(values(mask, kinds: [.phone,.privacy,.virtual], first: upper), ["13800138000转1234"])
            XCTAssertEqual(values(mask, kinds: [.phone,.virtual], first: upper), ["13800138000转1234"])
            let phone = ScanLine("13800138000", confidence: 1, box: numberBox)
            XCTAssertEqual(values(mask, kinds: [.phone,.privacy], first: phone), ["13800138000"])
        }
        for text in ["水衣字米水水*8000", "水衣水米水水*800", "水衣水米水水*80001", "水衣水米水水*4转8000"] {
            XCTAssertTrue(values(text, kinds: [.phone,.privacy], first: upper).isEmpty, text)
        }
    }

    func testMissingBarcodeCanVoteButNeverDeliverAlone() throws {
        var settings = ScanSettings()
        settings.requiresOrderNumber = true
        settings.kinds = [.barcode, .privacy, .phone]
        let a = ScanCandidate(kind: .barcode, value: "A", confidence: 1, direct: false, box: codeBox)
        let b = ScanCandidate(kind: .barcode, value: "B", confidence: 1, direct: false, box: codeBox)
        let core = try ScanCore(settings: settings)
        func frame(_ ms: Double, _ codes: [ScanCandidate], raw: String = "138****8000",
                   offset: CGFloat = 0, changed: Bool = false) -> ScanEvent? {
            let o = NumberParser.extract([ScanLine(raw, confidence: 0.96, box: numberBox.offsetBy(dx: offset, dy: 0))])
            let ticket = core.ticket(capturedMs: ms)
            let input = ScanObservation(candidates: o.candidates + codes, sceneChanged: changed, fields: o.fields)
            core.observeRisks(input, ticket: ticket, nowMs: ms + 420)
            return core.consume(input, ticket: ticket, nowMs: ms + 429)
        }
        XCTAssertNil(frame(0, [a]))
        XCTAssertNil(frame(400, []))
        XCTAssertEqual(core.performanceMetrics["decisionReasonCode"] as? Int, 13)
        let event = try XCTUnwrap(frame(800, [a]))
        XCTAssertEqual(core.deliver(event.id)?.candidates.map(\.value), ["138****8000","A"])
        for reason in ["order","multiple","move","scene","number","timeout","reset","lowEvidence"] {
            core.invalidate(resetDelivered: true, newSession: true)
            XCTAssertNil(frame(0, [a]))
            XCTAssertNil(frame(400, [], raw: reason == "lowEvidence" ? "138****800" : "138****8000"))
            switch reason {
            case "order": XCTAssertNil(frame(800, [b]))
            case "multiple": XCTAssertNil(frame(800, [a,b]))
            case "move": XCTAssertNil(frame(800, [], offset: 160))
            case "scene": XCTAssertNil(frame(800, [], changed: true))
            case "number": XCTAssertNil(frame(800, [], raw: "138****8111"))
            case "reset": core.invalidate(resetDelivered: true, newSession: true)
            default: break
            }
            XCTAssertNil(frame(reason == "timeout" ? 1300 : 1200, [a]), reason)
        }
        core.invalidate(resetDelivered: true, newSession: true)
        XCTAssertNil(frame(0, [a]))
        XCTAssertNil(frame(400, []))
        XCTAssertNil(frame(800, []))
        XCTAssertEqual(core.pendingCount, 0)
    }

    func testConflictingPositionRevokesPendingAndVotes() throws {
        var settings = ScanSettings()
        settings.kinds = [.barcode, .phone]
        settings.requiresOrderNumber = true
        settings.minimumConfirmations = 2
        let core = try ScanCore(settings: settings)
        let number = ScanCandidate(kind: .phone, value: "13800138000", confidence: 0.84, direct: false, box: numberBox)
        var time = 0.0
        func frame(_ box: CGRect) -> ScanEvent? {
            time += 200
            let code = ScanCandidate(kind: .barcode, value: "SS001", confidence: 1, direct: false, box: box)
            return core.consume(ScanObservation(candidates: [number, code]), ticket: core.ticket(capturedMs: time), nowMs: time+20)
        }
        XCTAssertNil(frame(codeBox))
        let pending = try XCTUnwrap(frame(codeBox))
        for box in [codeBox.offsetBy(dx: 300, dy: 0), codeBox.offsetBy(dx: 0, dy: -600), .zero] {
            XCTAssertNil(frame(box))
            XCTAssertEqual(core.processingLimited, "multipleTargets")
            XCTAssertEqual(core.candidateCount, 0)
        }
        XCTAssertNil(core.deliver(pending.id))
        XCTAssertNil(frame(codeBox))
        XCTAssertNotNil(frame(codeBox))
    }

    func testSingleImageConfirmsOneCompleteContactAndChecksOrder() throws {
        var settings = ScanSettings()
        settings.kinds = [.privacy, .phone]
        let masked = NumberParser.extract([ScanLine("138****8000", confidence: 0.9, box: numberBox)])
        let event = try XCTUnwrap(ScanCore.recognizeStill(masked, settings: settings))
        XCTAssertEqual(event.candidates.first?.kind, .privacy)
        XCTAssertEqual(event.hits, 1)
        XCTAssertEqual(event.method, "singleImage")
        let live = try ScanCore(settings: settings)
        XCTAssertNil(live.consume(masked, ticket: live.ticket(capturedMs: 0), nowMs: 10))
        let phone = NumberParser.extract([ScanLine("13800138000", confidence: 0, box: numberBox)])
        XCTAssertNil(try ScanCore.recognizeStill(phone, settings: settings))
        settings.minimumConfidence = 0
        settings.highConfidence = 1
        XCTAssertEqual(try ScanCore.recognizeStill(phone, settings: settings)?.candidates.first?.kind, .phone)
        settings.requiresOrderNumber = true
        settings.kinds.insert(.barcode)
        XCTAssertNil(try ScanCore.recognizeStill(masked, settings: settings))
        let code = ScanCandidate(kind: .barcode, value: "SS001", confidence: 1, direct: false, box: codeBox)
        let pair = ScanObservation(candidates: masked.candidates + [code], fields: masked.fields)
        XCTAssertEqual(try ScanCore.recognizeStill(pair, settings: settings)?.candidates.count, 2)
        let other = ScanCandidate(kind: .barcode, value: "SS002", confidence: 1, direct: false, box: codeBox)
        XCTAssertNil(try ScanCore.recognizeStill(ScanObservation(candidates: pair.candidates + [other]), settings: settings))
    }

    func testDirectReplacementUsesOnlyVotesForCurrentOrder() throws {
        var settings = ScanSettings()
        settings.kinds = [.barcode, .phone, .privacy]
        settings.requiresOrderNumber = true
        settings.minimumConfirmations = 2
        settings.orderNumberPattern = "SS[0-9]{3}"
        settings.barcodeFormats = ["CODE_128"]
        let core = try ScanCore(settings: settings)
        let phone = ScanCandidate(kind: .phone, value: "13800138000", confidence: 0.84, direct: false, box: numberBox)
        func code(_ value: String, format: String = "CODE_128") -> ScanCandidate {
            ScanCandidate(kind: .barcode, value: value, confidence: 1, direct: false, box: codeBox, barcodeFormat: format)
        }
        var time = 0.0
        func frame(_ candidates: ScanCandidate...) -> ScanEvent? {
            time += 200
            return core.consume(ScanObservation(candidates: candidates), ticket: core.ticket(capturedMs: time), nowMs: time+20)
        }

        XCTAssertNil(frame(phone, code("SS001")))
        XCTAssertNil(frame(phone, code("SS002")))
        XCTAssertNil(frame(phone))
        let second = try XCTUnwrap(frame(phone, code("SS002"), code("123", format: "EAN_13")))
        XCTAssertEqual(core.deliver(second.id)?.candidates.map(\.value), [phone.value, "SS002"])
        XCTAssertNil(frame(phone, code("SS002")))
        XCTAssertNil(frame(phone, code("SS003")))
        XCTAssertNotNil(frame(phone, code("SS003")))
    }

    func testAmbiguityCancelsPendingResultAndVotes() throws {
        var settings = ScanSettings()
        settings.kinds = [.barcode, .phone, .privacy, .virtual]
        settings.minimumConfirmations = 2
        settings.requiresOrderNumber = true
        let core = try ScanCore(settings: settings)
        let virtual = ScanCandidate(kind: .virtual, value: "13800138000转1234", confidence: 0.9, direct: false, box: numberBox)
        let a = ScanCandidate(kind: .barcode, value: "SS001", confidence: 1, direct: false, box: codeBox)
        let b = ScanCandidate(kind: .barcode, value: "SS002", confidence: 1, direct: false, box: codeBox)
        func frame(_ time: Double, _ candidates: ScanCandidate...) -> ScanEvent? {
            core.consume(ScanObservation(candidates: candidates), ticket: core.ticket(capturedMs: time), nowMs: time+20)
        }

        XCTAssertNil(frame(0, a, virtual))
        let prepared = try XCTUnwrap(frame(200, a, virtual))
        XCTAssertNil(frame(400, a, b, virtual))
        XCTAssertNil(core.deliver(prepared.id))
        XCTAssertNil(frame(600, a, virtual))
        XCTAssertEqual(frame(800, a, virtual)?.candidates.map(\.kind), [.virtual, .barcode])
    }
}
