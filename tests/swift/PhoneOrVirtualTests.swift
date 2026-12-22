import XCTest
@testable import SmartScannerRules

final class PhoneOrVirtualTests: XCTestCase {
    private let main = "15500001111转123"
    private let other = "18600002222转4567"
    private let mobile = "13900003333"

    private func observation(_ rows: [String], spacing: Int = 30, confidence: Double = 0.99) -> ScanObservation {
        let lines = rows.enumerated().map { i, text in
            ScanLine(text, confidence: confidence, box: CGRect(x: 20, y: 40+i*spacing, width: 260, height: 28))
        }
        return NumberParser.extract(lines, lineBreaks: true, imageBounds: CGRect(x: 0, y: 0, width: 300, height: 180))
    }

    private func results(_ inputs: [ScanObservation], mlkit: Bool = false) throws -> [String] {
        var settings = ScanSettings()
        if mlkit { settings.minimumConfidence = 0; settings.highConfidence = 1 }
        let core = try ScanCore(settings: settings)
        var values = [String]()
        for (frame, o) in inputs.enumerated() {
            let time = Double(frame * 200)
            let ticket = core.ticket(capturedMs: time)
            core.observeRisks(o, ticket: ticket, nowMs: time + 20)
            if let e = core.consume(o, ticket: ticket, nowMs: time + 40),
               let value = core.deliver(e.id)?.candidates.first?.value { values.append(value) }
        }
        return values
    }

    func testPriorityWithoutLabelsAndBackupDemotion() throws {
        for rows in [[main, other], [mobile, main], ["备用号码：" + other, main], ["虚抆号码：" + main, other]] {
            let o = observation(rows)
            XCTAssertEqual(try results([o, o]), [])
            XCTAssertEqual(try results([o, o, o]), [main], rows.joined())
        }
        let unknown = observation([main, other], confidence: 0)
        XCTAssertEqual(try results([unknown, unknown, unknown], mlkit: true), [main])
    }

    func testIncompleteMainBlocksBackup() throws {
        for top in ["1550000111转123", "15500001111转12", "1550000111"] {
            let o = observation([top, "备用号码：" + other])
            XCTAssertEqual(try results([o, o, o, o]), [], top)
        }
    }

    func testSingleLineAndSeparatedRows() throws {
        XCTAssertEqual(try results([observation([mobile])]), [mobile])
        let distant = observation([main, other], spacing: 80)
        XCTAssertEqual(try results([distant]), [])
        let masked = observation(["138****1234", main])
        XCTAssertEqual(try results([masked, masked, masked]), [main])
    }

    func testConflictingDigitsRequireFreshVotes() throws {
        var blurry = observation([mobile])
        blurry.layoutMetrics["numberNeedsConfirmation"] = 1
        let conflict = observation(["13900003338"])
        let clear = observation([mobile])
        XCTAssertEqual(try results([blurry, conflict, clear, clear]), [])
        XCTAssertEqual(try results([blurry, conflict, clear, clear, clear]), [mobile])
    }

    func testRereadPreservesBothSidesOfSeparator() throws {
        typealias Row = PhoneLayout.NumberRow
        XCTAssertTrue(try XCTUnwrap(Row("1550001111,123")).accepts(XCTUnwrap(Row(main))))
        XCTAssertTrue(try XCTUnwrap(Row("1550001111转1234")).accepts(XCTUnwrap(Row(main+"4"))))
        XCTAssertTrue(try XCTUnwrap(Row("1390000333")).accepts(XCTUnwrap(Row(mobile))))
        XCTAssertFalse(try XCTUnwrap(Row("1550001111转124")).accepts(XCTUnwrap(Row(main))))
        XCTAssertFalse(try XCTUnwrap(Row("1550001111转123")).accepts(XCTUnwrap(Row("15500001111"))))
        XCTAssertNil(Row("138****1234"))
    }
    private func wrapped(_ lines: [ScanLine], slope: CGFloat = 0, phone: Bool = true, ext: Bool = true) -> PhoneLayout.Wrap? {
        PhoneLayout.wrap(lines, slopes: [slope] + Array(repeating: 0, count: lines.count-1),
            heights: lines.map { $0.box.height }, phone: phone, ext: ext)
    }

    func testWrappedAddressNumbers() {
        let tail = ScanLine("00003333", confidence: 0.99, box: CGRect(x: 10,y: 40,width: 70,height: 30))
        let head = ScanLine("139", confidence: 0.99, box: CGRect(x: 180,y: 10,width: 40,height: 30))
        let label = ScanLine("公寓10号楼", confidence: 0.94, box: CGRect(x: 10,y: 10,width: 130,height: 30))
        XCTAssertEqual(wrapped([head,label,tail])?.number, mobile)
        XCTAssertNil(wrapped([head,label,tail], phone: false))
        XCTAssertNil(wrapped([head,tail]))
        let tilted = ScanLine("139000033", confidence: 0.99, box: CGRect(x: 155,y: 10,width: 70,height: 25))
        let end = ScanLine("33", confidence: 0.99, box: CGRect(x: 10,y: 90,width: 25,height: 25))
        XCTAssertEqual(wrapped([tilted,end], slope: -0.47)?.number, mobile)
        XCTAssertNil(wrapped([tilted,end]))
    }

    func testWrappedContextAndQuantityGuards() {
        let tail = ScanLine("003333", confidence: 0.95, box: CGRect(x: 10,y: 40,width: 65,height: 30))
        func line(_ text: String) -> ScanLine {
            ScanLine(text, confidence: 0.90, box: CGRect(x: 10,y: 10,width: 200,height: 30))
        }
        let address = line("5号楼313张先生13900")
        XCTAssertEqual(wrapped([address,tail])?.number, mobile)
        for bad in ["商品数量13900","单价13900","订单编号13900","5号楼313室","139****13900"] {
            XCTAssertNil(wrapped([line(bad),tail]))
        }
        let price = ScanLine("1.00", confidence: 0.9, box: CGRect(x: 120,y: 40,width: 60,height: 30))
        XCTAssertNil(wrapped([address,tail,price]))
        XCTAssertNil(wrapped([address,tail,tail]))
    }

    func testSmallExtensionAndDuplicateMustAgree() throws {
        func head(_ text: String) -> ScanLine {
            ScanLine(text, confidence: 0.98, box: CGRect(x: 10,y: 10,width: 220,height: 32))
        }
        let zero = ScanLine("0", confidence: 0.70, box: CGRect(x: 12,y: 46,width: 11,height: 14))
        let lines = [head(main),zero]
        XCTAssertEqual(wrapped(lines)?.number, main+"0")
        XCTAssertNil(wrapped(lines, ext: false))
        XCTAssertNil(wrapped([head(main),head("商品数量1")]))
        let duplicate = [head("155000011111转123"),zero]
        let pair = try XCTUnwrap(wrapped(duplicate))
        XCTAssertNil(pair.joined(duplicate))
        XCTAssertNil(pair.joined(duplicate,retry: "15500001111转124"))
        XCTAssertEqual(pair.joined(duplicate,retry: main)?.first?.text,main+"0")
    }

    func testExistingSingleLineLayoutsDoNotTriggerJoining() {
        let layouts = [
            ["手机号码:13900003333","********#1"],
            ["手机号码:138****1234","虚拟号码:15500001111转1234","备用号码:18600002222转4567"],
            ["156****1234","15500001111转123","********#5"],
            ["17500001111,615","133****1234","淘宝闪购 #7"],
            ["172****1234","15500001111转413","******#1"],
            ["手机号码:176****1234","虚拟号码:15500001111转1872","备用号码:13100002222转4484"],
            ["13300003333","手机尾号:3333","****** #66"]
        ]
        for layout in layouts {
            let lines = layout.enumerated().map { i, text in
                ScanLine(text, confidence: 0.98, box: CGRect(x: 10, y: 10+i*30, width: 210, height: 28))
            }
            XCTAssertNil(wrapped(lines))
        }
    }
}

extension PhoneOrVirtualTests {
    func testAddressScoreUsesOnlyLastDigits() throws {
        let box = CGRect(x: 10,y: 10,width: 200,height: 30)
        let head = ScanLine("三栋张先生13900", confidence: 0.62, box: box,
            characterConfidences: Array(repeating: 0.25,count: 5) + Array(repeating: 0.99,count: 5))
        let tail = ScanLine("003333", confidence: 0.98, box: CGRect(x: 10,y: 40,width: 75,height: 30),
            characterConfidences: Array(repeating: 0.99,count: 6))
        let lines = [head,tail]
        let pair = try XCTUnwrap(wrapped(lines))
        XCTAssertTrue(pair.clear(lines))
        XCTAssertEqual(pair.joined(lines)?.first?.text,mobile)
        let weak = ScanLine(head.text, confidence: 0.95, box: box, characterConfidences: Array(repeating: 0.41,count: 10))
        XCTAssertNil(wrapped([weak,tail]))
        let price = ScanLine("商品数量13900", confidence: 0.95, box: box)
        XCTAssertNil(wrapped([price,tail]))
    }

    func testWeakHeadCannotChangeDigitsOrGetFastVote() throws {
        let upper = ScanLine("张先生13900", confidence: 0.87, box: CGRect(x: 10,y: 10,width: 200,height: 30),
            characterConfidences: Array(repeating: 0.76,count: 8))
        let tail = ScanLine("003333", confidence: 0.92, box: CGRect(x: 10,y: 40,width: 70,height: 30))
        let rows = [upper,tail]
        let pair = try XCTUnwrap(PhoneLayout.wrap(rows,slopes:[0,0],heights:[30,30],phone:true,ext:true,allowRetry:true))
        XCTAssertNil(pair.joined(rows,retry:"张先生13901"))
        XCTAssertNil(pair.joined(rows,retry:"***13900"))
        XCTAssertEqual(pair.joined(rows,retry:"张先生13900")?.first?.text,mobile)
        XCTAssertFalse(pair.clear(rows))
    }

    func testMissingTailRequiresVerifiedReread() throws {
        let upper = ScanLine("张先生13900", confidence: 0.98, box: CGRect(x: 10,y: 10,width: 200,height: 30))
        let tail = ScanLine("00333", confidence: 0.82, box: CGRect(x: 10,y: 40,width: 70,height: 30))
        let lines = [upper,tail]
        XCTAssertNil(wrapped(lines))
        let pair = try XCTUnwrap(PhoneLayout.wrap(lines,slopes:[0,0],heights:[30,30],phone:true,ext:true,allowRetry:true))
        XCTAssertNil(pair.joined(lines))
        XCTAssertNil(pair.joined(lines,retry:"00333"))
        XCTAssertNil(pair.joined(lines,retry:"001344"))
        XCTAssertEqual(pair.joined(lines,retry:"003333")?.first?.text,mobile)
        XCTAssertFalse(pair.clear(lines))
    }

    func testFastWrapRequiresTwoClearFramesAndNoConflict() throws {
        var clear = observation([mobile])
        clear.layoutMetrics["numberNeedsConfirmation"] = 1
        clear.layoutMetrics["clearWrap"] = 1
        var weak = clear
        weak.layoutMetrics["clearWrap"] = 0
        XCTAssertEqual(try results([clear]),[])
        XCTAssertEqual(try results([clear,clear]),[mobile])
        XCTAssertEqual(try results([weak,clear]),[])
        XCTAssertEqual(try results([clear,weak]),[])
        XCTAssertEqual(try results([weak,weak,weak]),[mobile])
        var conflict = observation(["13900003339"])
        conflict.layoutMetrics = clear.layoutMetrics
        XCTAssertEqual(try results([conflict,clear,clear]),[])
        XCTAssertEqual(try results([conflict,clear,clear,clear]),[mobile])
    }

    func testNarrowSeparatorRequiresMatchingReread() throws {
        let upper = ScanLine("155000011111#123", confidence: 0.98, box: CGRect(x: 10,y: 10,width: 220,height: 32))
        let tail = ScanLine("0", confidence: 0.90, box: CGRect(x: 12,y: 46,width: 11,height: 14))
        let rows = [upper,tail]
        let pair = try XCTUnwrap(PhoneLayout.wrap(rows,slopes:[0,0],heights:[32,14],phone:true,ext:true,allowRetry:true))
        XCTAssertNil(pair.joined(rows))
        XCTAssertNil(pair.joined(rows,retry:"15500001111124"))
        XCTAssertEqual(pair.joined(rows,retry:"15500001111123")?.first?.text,main+"0")
        XCTAssertFalse(pair.clear(rows))
    }

    func testWeakExtensionDigitNeedsMatchingReread() throws {
        XCTAssertTrue(PhoneLayout.isWeakExtensionDigit("0", confidence: 0.35))
        XCTAssertFalse(PhoneLayout.isWeakExtensionDigit("0", confidence: 0.349))
        XCTAssertFalse(PhoneLayout.isWeakExtensionDigit("0", confidence: 0.50))
        XCTAssertFalse(PhoneLayout.isWeakExtensionDigit("00", confidence: 0.40))
        XCTAssertFalse(PhoneLayout.isWeakExtensionDigit("*", confidence: 0.40))
        let rows = [ScanLine(main, confidence: 0.98, box: CGRect(x: 10,y: 10,width: 220,height: 32)),
                    ScanLine("0", confidence: Double(Float(0.35)), box: CGRect(x: 12,y: 46,width: 11,height: 14))]
        let pair = try XCTUnwrap(PhoneLayout.wrap(rows, slopes: [0,0], heights: [32,14], phone: false, ext: true, allowRetry: true))
        XCTAssertNil(pair.joined(rows))
        XCTAssertNil(pair.joined(rows, retry: "1"))
        XCTAssertEqual(pair.joined(rows, retry: "0")?.first?.text, main+"0")
        XCTAssertFalse(pair.clear(rows))
        XCTAssertNil(PhoneLayout.wrap(rows, slopes: [0,0], heights: [32,14], phone: true, ext: false, allowRetry: true))
    }

    func testFocusRequiresStableScene() {
        let ref = SceneFingerprint(values: Array(repeating:0.50,count:128))
        XCTAssertTrue(PhoneLayout.stable(ref,ref))
        XCTAssertFalse(PhoneLayout.stable(ref,SceneFingerprint(values:[])))
        XCTAssertFalse(PhoneLayout.stable(ref,SceneFingerprint(values:[0.80]+Array(repeating:0.50,count:127))))
        XCTAssertFalse(PhoneLayout.stable(ref,SceneFingerprint(values:Array(repeating:0.61,count:128))))
    }
}
