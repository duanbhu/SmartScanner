import XCTest
@testable import SmartScannerRules

final class FieldAnalysisTests: XCTestCase {
    let bounds=CGRect(x:0,y:0,width:300,height:240)
    func parse(_ text:String,clipped:Bool=false)->ScanObservation {
        let box=CGRect(x:20,y:60,width:240,height:20)
        return NumberParser.extract([ScanLine(text,confidence:0.99,box:box)],lineBreaks:true,imageBounds:bounds,clippedBoxes:clipped ? [box] : [])
    }
    func core()->ScanCore { var s=ScanSettings();s.kinds=[.phone,.virtual];s.highConfidence=1;return try! ScanCore(settings:s) }
    func frame(_ c:ScanCore,_ n:Int,_ o:ScanObservation)->ScanEvent? { let t=Double(n)*200;return c.consume(o,ticket:c.ticket(capturedMs:t),nowMs:t+40) }
    func testLivePrivacyLocalExtractionAndDenseMasks() throws {
        var settings = ScanSettings()
        settings.kinds = [.phone, .privacy]
        for (samples, expected) in [
            (["张** 138****8000","姓名：赵** 电话：138****8000","138****8000（备用）"], "138****8000"),
            (["水水冰水水水水8000","水水米水米水水8000","水水冰水米水水8000"], "1******8000"),
            (["138水水米水8000","138****8000","138水水冰水水8000"], "138****8000")
        ] {
            let c = try ScanCore(settings: settings)
            for (i, raw) in samples.enumerated() {
                let t = Double(i * 200), ticket = c.ticket(capturedMs: t), o = parse(raw)
                c.observeRisks(o, ticket: ticket, nowMs: t+10)
                let event = c.consume(o, ticket: ticket, nowMs: t+20)
                if i < 2 { XCTAssertNil(event, raw); continue }
                let result = try XCTUnwrap(event, raw)
                XCTAssertEqual(result.hits, 3)
                XCTAssertEqual(c.deliver(result.id)?.candidates.first?.value, expected)
            }
        }
    }

    func testNextLabelAfterPrefixlessRecoveredMask() throws {
        var settings = ScanSettings()
        settings.kinds = [.phone, .privacy]
        let c = try ScanCore(settings: settings)
        let weak = parse("水水米水米水水8000")
        XCTAssertNil(frame(c, 0, weak))
        XCTAssertNil(frame(c, 1, weak))
        let pending = try XCTUnwrap(frame(c, 2, weak))
        XCTAssertEqual(c.deliver(pending.id)?.candidates.first?.kind, .privacy)
        XCTAssertEqual(frame(c, 3, parse("13912341234"))?.candidates.first?.kind, .phone)
    }

    func testUncertainMaskPreservesOnlyMatchingPrivacyVotes() throws {
        var settings = ScanSettings()
        settings.kinds = [.phone, .privacy]
        settings.confirmations[.privacy] = 2
        let good = parse("138****8000")
        let c = try ScanCore(settings: settings)
        XCTAssertNil(frame(c, 0, good))
        XCTAssertNil(frame(c, 1, parse("138米水8000")))
        XCTAssertEqual(frame(c, 2, good)?.hits, 2)
        for bad in ["138米水8001", "138水水水水8001", "139水水水水8000", "138****800"] {
            let switched = try ScanCore(settings: settings)
            XCTAssertNil(frame(switched, 0, good))
            XCTAssertNil(frame(switched, 1, parse(bad)))
            XCTAssertNil(frame(switched, 2, good), bad)
            XCTAssertEqual(frame(switched, 3, good)?.hits, 2, bad)
        }
    }

    func testWeakPrivacyIsLiveOnlyAndCannotAuthorizeDialing() throws {
        var settings = ScanSettings()
        settings.kinds = [.phone, .privacy]
        let weak = parse("138水水米水8000")
        XCTAssertNil(try ScanCore.recognizeStill(weak, settings: settings))
        let disabled = core(), live = try ScanCore(settings: settings)
        for n in 0...3 { XCTAssertNil(frame(disabled, n, weak)) }
        XCTAssertNil(frame(live, 0, weak))
        for n in 1...4 { XCTAssertNil(frame(live, n, parse("13800138000"))) }
        for raw in ["4444444", "水水水水水水800", "水水水水水水80001", "138斗米关大8000", "张** 8000",
                    "水水字字水水水8000", "****1234室", "SF138****8000", "地址：水水水水水水8000", "138水水米水\n8000"] {
            let c = try ScanCore(settings: settings)
            for n in 0...3 { XCTAssertNil(frame(c, n, parse(raw)), raw) }
        }
        let phone = try ScanCore(settings: settings)
        XCTAssertEqual(frame(phone, 0, parse("13844448000"))?.candidates.first?.kind, .phone)
    }

    func testPrivacyRecoversWithoutAuthorizingUnmaskedDigits() throws {
        var settings = ScanSettings()
        settings.kinds = [.phone, .privacy, .virtual]
        let c = try ScanCore(settings: settings)
        XCTAssertNil(frame(c, 0, parse("138斗米关大8000")))
        let good = parse("138****8000")
        XCTAssertNil(frame(c, 1, good))
        XCTAssertNil(frame(c, 2, good))
        let pending = try XCTUnwrap(frame(c, 3, good))
        XCTAssertEqual(c.deliver(pending.id)?.candidates.first?.kind, .privacy)
        for n in 4...8 { XCTAssertNil(frame(c, n, parse("13800138000"))) }
        for n in 9...13 { XCTAssertNil(frame(c, n, parse("13800138000转1234"))) }
    }

    func testMaskedTailRequiresFreshMatchingVotes() throws {
        var settings = ScanSettings()
        settings.kinds = [.phone, .privacy]
        settings.confirmations[.privacy] = 2
        let c = try ScanCore(settings: settings)
        let incomplete = parse("*******800")
        let good = parse("*******8000")
        XCTAssertNil(frame(c, 0, incomplete))
        XCTAssertNil(frame(c, 1, good))
        XCTAssertNil(frame(c, 2, parse("*******8001")))
        XCTAssertNil(frame(c, 3, good))
        let pending = try XCTUnwrap(frame(c, 4, good))
        XCTAssertNil(frame(c, 5, incomplete))
        XCTAssertNil(c.deliver(pending.id))
        XCTAssertNil(frame(c, 6, good))
        let confirmed = try XCTUnwrap(frame(c, 7, good))
        XCTAssertEqual(c.deliver(confirmed.id)?.hits, 2)
    }

    func testSharedFieldFixtures() throws {
        let root=URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
        let rows=try JSONSerialization.jsonObject(with:Data(contentsOf:root.appendingPathComponent("Fixtures/fields.json"))) as! [[String:Any]]
        for row in rows {
            let lines=(row["lines"] as! [[String:Any]]).map { r -> ScanLine in let b=r["box"] as! [Double];return ScanLine(r["text"] as! String,confidence:0.99,box:CGRect(x:b[0],y:b[1],width:b[2],height:b[3])) }
            let result=NumberParser.extract(lines,lineBreaks:row["lineBreaks"] as! Bool,imageBounds:bounds)
            XCTAssertEqual(result.candidates.map(\.value).sorted(),(row["values"] as! [String]).sorted(),row["name"] as! String)
            XCTAssertEqual(result.fields.filter { !$0.risks.isEmpty }.count,row["riskyFields"] as! Int,row["name"] as! String)
        }
    }
    func testIncompleteExtensionNeedsFreshCleanFramesAfterMissingOCRAndExpiry() {
        let c=core();XCTAssertNil(frame(c,0,parse("13800138000转5")))
        for n in 1...40 { XCTAssertNil(frame(c,n,ScanObservation(candidates:[]))) }
        c.cleanup(nowMs:9000)
        XCTAssertNil(frame(c,46,ScanObservation(candidates:[])))
        XCTAssertNil(frame(c,47,parse("13800138000转1234")))
        XCTAssertNil(frame(c,48,parse("13800138000转1234")))
        XCTAssertNotNil(frame(c,49,parse("13800138000转1234")))
    }
    func testRiskRevokesPendingAndOldVotes() {
        let c=core()
        for n in 0..<2 { XCTAssertNil(frame(c,n,parse("13800138000"))) }
        XCTAssertNil(frame(c,2,parse("13800138000转5")))
        for n in 3...4 { XCTAssertNil(frame(c,n,parse("13800138000转1234"))) }
        let pending=frame(c,5,parse("13800138000转1234"))!
        XCTAssertEqual(c.pendingCount,1)
        XCTAssertNil(frame(c,6,parse("13800138000转5")))
        XCTAssertNil(c.deliver(pending.id));XCTAssertEqual(c.pendingCount,0)
    }
    func testNearEdgeDoesNotBlockButClippedDoes() {
        let c=core();XCTAssertNil(frame(c,0,parse("13800138000",clipped:true)))
        XCTAssertNil(frame(c,1,parse("13800138000")))
        XCTAssertNotNil(frame(c,2,parse("13800138000")))
        var gray=[UInt8](repeating:255,count:100*40);let b=CGRect(x:75,y:8,width:24,height:20)
        XCTAssertFalse(BoundaryPixels.clipped(gray,width:100,height:40,box:b))
        for y in 12...16 { gray[y*100+99]=0 }
        XCTAssertTrue(BoundaryPixels.clipped(gray,width:100,height:40,box:b))
    }
    func testClippingRecoversWithSmallVisibleBorderInNarrowROI() {
        let image=CGRect(x:0,y:0,width:300,height:116)
        func observation(_ y:CGFloat,_ clipped:Bool)->ScanObservation {
            let b=CGRect(x:20,y:y,width:240,height:80)
            return NumberParser.extract([ScanLine("13800138000",confidence:0.99,box:b)],imageBounds:image,clippedBoxes:clipped ? [b] : [])
        }
        let c=core();XCTAssertNil(frame(c,0,observation(0,true)))
        XCTAssertNil(frame(c,1,observation(8,true)))
        XCTAssertEqual(frame(c,2,observation(8,true))?.candidates[0].value,"13800138000")
    }
    func testCompletePhoneAtVerticalEdgeUsesConfidenceFastPath() throws {
        let b=CGRect(x:20,y:36,width:240,height:80),image=CGRect(x:0,y:0,width:300,height:116)
        func observation(_ text:String,_ score:Double=0.99,_ horizontal:Bool=false)->ScanObservation {
            NumberParser.extract([ScanLine(text,confidence:score,box:b)],imageBounds:image,clippedBoxes:horizontal ? [b] : [],verticalClippedBoxes:[b])
        }
        let c=try ScanCore(settings:ScanSettings()),o=observation("13800138000")
        let t=c.ticket(capturedMs:0);c.observeRisks(o,ticket:t,nowMs:20)
        let e=c.consume(o,ticket:t,nowMs:40)
        XCTAssertEqual(e?.method,"confidence");XCTAssertEqual(e?.hits,1)
        XCTAssertNotNil(e.flatMap{c.deliver($0.id)})
        let low=try ScanCore(settings:ScanSettings())
        XCTAssertNil(frame(low,0,observation("13800138000",0.95)));XCTAssertNil(frame(low,1,observation("13800138000",0.95)))
        XCTAssertEqual(frame(low,2,observation("13800138000",0.95))?.method,"votes")
        for risky in [observation("13800138000转5")] {
            let blocked=try ScanCore(settings:ScanSettings());for n in 0..<5 { XCTAssertNil(frame(blocked,n,risky)) }
        }
    }
    func testNormalWrappedPhoneAndIndependentPrivacy() {
        let c=core();let o=NumberParser.extract([ScanLine("18379957",confidence:0.99,box:CGRect(x:20,y:50,width:200,height:20)),ScanLine("195",confidence:0.99,box:CGRect(x:20,y:80,width:60,height:20))],lineBreaks:true,imageBounds:bounds)
        XCTAssertNil(frame(c,0,o));XCTAssertNil(frame(c,1,o));XCTAssertEqual(frame(c,2,o)?.candidates.first?.value,"18379957195")
        let d=core();let p=NumberParser.extract([ScanLine("15543492474_5",confidence:0.99,box:CGRect(x:20,y:50,width:240,height:20)),ScanLine("159****4433",confidence:0.99,box:CGRect(x:20,y:80,width:220,height:20))],lineBreaks:true,imageBounds:bounds)
        for n in 0..<10 { XCTAssertNil(frame(d,n,p)) }
    }
    func testRetryBudgetDeadlinesAndCircuitBreaker() {
        let b=LocalRetryBudget();XCTAssertNil(b.deadline(captured:0,now:100,maxAge:2000,thermalAllowed:true,newerFrameReady:false))
        b.recordRegular(100)
        XCTAssertEqual(b.deadline(captured:0,now:100,maxAge:2000,thermalAllowed:true,newerFrameReady:false),400)
        XCTAssertNil(b.deadline(captured:0,now:1950,maxAge:2000,thermalAllowed:true,newerFrameReady:false))
        XCTAssertNil(b.deadline(captured:0,now:100,maxAge:2000,thermalAllowed:false,newerFrameReady:false))
        XCTAssertNil(b.deadline(captured:0,now:100,maxAge:2000,thermalAllowed:true,newerFrameReady:true))
        b.recordLocal(301);XCTAssertTrue(b.disabled)
        XCTAssertNil(b.deadline(captured:0,now:100,maxAge:2000,thermalAllowed:true,newerFrameReady:false))
    }
    func testRetryDoesNotAddAnotherVoteAndIsOncePerField() {
        let c=core();let o=parse("13800138000转5");let t=c.ticket(capturedMs:0)
        c.observeRisks(o,ticket:t,nowMs:20)
        let retry=c.retryRequest()!;XCTAssertTrue(c.reserveRetry(retry));XCTAssertNil(c.retryRequest())
        let complete=parse("13800138000转1234")
        XCTAssertNil(c.consume(complete,ticket:t,nowMs:100));XCTAssertNil(c.consume(complete,ticket:t,nowMs:110))
        XCTAssertNil(frame(c,1,complete));XCTAssertNotNil(frame(c,2,complete))
    }
    func testDisabledPrivacyRevokesPendingAndRescanPreservesRisk() {
        let c=core()
        let event=frame(c,2,parse("13800138000")) // use three distinct frames
        XCTAssertNil(event);XCTAssertNil(frame(c,3,parse("13800138000")))
        let pending=frame(c,4,parse("13800138000"))!
        XCTAssertNil(frame(c,5,parse("138****8000")));XCTAssertNil(c.deliver(pending.id))
        c.invalidate(resetDelivered:true)
        for n in 6...12 { XCTAssertNil(frame(c,n,parse("13800138000"))) }
    }
    func testReadableVirtualResolvesClippingButPrivacyRemainsBlocked() {
        let c=core();XCTAssertNil(frame(c,0,parse("13800138000转5",clipped:true)))
        let b=CGRect(x:1,y:60,width:297,height:20)
        let near=NumberParser.extract([ScanLine("13800138000转123",confidence:0.99,box:b)],imageBounds:bounds,clippedBoxes:[b])
        XCTAssertNil(frame(c,1,near));XCTAssertNil(frame(c,2,near));XCTAssertEqual(frame(c,3,near)?.candidates[0].value,"13800138000转123")
        let d=core();XCTAssertNil(frame(d,0,parse("13800138000")));XCTAssertNil(frame(d,1,parse("138斗米关大8000",clipped:true)))
        for n in 2...8 { XCTAssertNil(frame(d,n,parse("13800138000转123"))) }
    }
    func testLocalConflictDoesNotResolveOriginalRisk() {
        let raw=parse("13800138000转5")
        XCTAssertFalse(raw.reconcilingLocal(parse("13800138000转1234")).fields[0].risks.isEmpty)
        XCTAssertTrue(raw.reconcilingLocal(parse("13800138000转5123")).fields[0].risks.isEmpty)
        let masked=parse("138斗米关大8000")
        XCTAssertFalse(masked.reconcilingLocal(parse("13800138000转1234")).fields[0].risks.isEmpty)
    }
    func testFieldCapacityAndAmbiguousSelectionRevokesPending() {
        let c=core();var pending:ScanEvent?
        for n in 0...2 { pending=frame(c,n,parse("13800138000")) }
        let fields=[ScanField(anchor:CGRect(x:20,y:90,width:240,height:20),box:CGRect(x:20,y:90,width:240,height:20),candidates:[],baseHint:"13900139000"),ScanField(anchor:CGRect(x:20,y:130,width:240,height:20),box:CGRect(x:20,y:130,width:240,height:20),candidates:[],baseHint:"13700137000")]
        XCTAssertNil(frame(c,3,ScanObservation(candidates:[],fields:fields,imageBounds:bounds)))
        XCTAssertNil(c.deliver(pending!.id))
        for n in 4...103 { _=frame(c,n,parse("1380013"+String(format:"%04d",n))) }
        XCTAssertLessThanOrEqual(c.trackedFieldCount,32)
    }

    func testChangedInterpretationRevokesPendingAndDigitErrorsNeedConfirmation() {
        let c=core();var event:ScanEvent?
        for n in 0...2 { event=frame(c,n,parse("13800138000")) }
        XCTAssertNil(frame(c,3,parse("13800138000转1234")))
        XCTAssertNil(c.deliver(event!.id))
        XCTAssertNil(frame(c,4,parse("13800138000转1234")))
        XCTAssertNotNil(frame(c,5,parse("13800138000转1234")))
        let d=core();XCTAssertNil(frame(d,0,parse("13800138000转5")))
        XCTAssertNil(frame(d,1,parse("13800138001")));XCTAssertNil(frame(d,2,parse("13800138001")))
        XCTAssertEqual(frame(d,3,parse("13800138001"))?.hits,3)
    }

    func testSingleLineDoesNotConsumeUnrelatedFollowingRows() {
        for text in ["13800138000","13800138000转1234"] {
            for next in ["请勿泄漏", "谢谢惠顾", "2.50", "份数：2"] {
                let o=NumberParser.extract([ScanLine(text,confidence:0.99,box:CGRect(x:20,y:50,width:240,height:20)),ScanLine(next,confidence:0.99,box:CGRect(x:20,y:80,width:100,height:20))],lineBreaks:true,imageBounds:bounds)
                XCTAssertEqual(o.candidates.map(\.value),[text],"\(text) + \(next)")
                XCTAssertTrue(o.fields[0].risks.isEmpty,"\(text) + \(next)")
            }
        }
    }

    func testIndependentPrivacyCannotPoisonStagedSingleLine() {
        for main in ["15543492474", "15543492474_5559"] {
            for reversed in [false,true] {
                var lines=[ScanLine(main,confidence:0.99,box:CGRect(x:20,y:29,width:320,height:61)),ScanLine("159****4433",confidence:0.99,box:CGRect(x:21,y:74,width:218,height:53))]
                if reversed { lines.reverse() }
                let o=NumberParser.extract(lines,lineBreaks:true,imageBounds:CGRect(x:0,y:0,width:360,height:162))
                let c=core();var delivered:[String]=[]
                for n in 0..<4 {
                    let t=Double(n)*200;let ticket=c.ticket(capturedMs:t)
                    c.observeRisks(o,ticket:ticket,nowMs:t+20)
                    if let pending=c.consume(o,ticket:ticket,nowMs:t+40),let event=c.deliver(pending.id){delivered+=event.candidates.map(\.value)}
                }
                XCTAssertEqual(delivered,[main.replacingOccurrences(of:"_",with:"转")])
            }
        }
    }
    func testDifferentTargetDoesNotInheritOldRiskAtSamePosition() {
        let c=core();XCTAssertNil(frame(c,0,parse("13800138000转5")))
        XCTAssertNil(frame(c,1,parse("13900139000")));XCTAssertNil(frame(c,2,parse("13900139000")))
        let pending=frame(c,3,parse("13900139000"))!
        XCTAssertEqual(c.deliver(pending.id)?.candidates[0].value,"13900139000")
        XCTAssertNil(frame(c,4,parse("13800138000")));XCTAssertNil(frame(c,5,parse("13800138000")))
        XCTAssertEqual(frame(c,6,parse("13800138000"))?.hits,3)
    }
    func testWrappedExtensionRequiresStandaloneLastDigit() {
        let head = ScanLine("13800138000转821", confidence: 0.99, box: CGRect(x: 20, y: 50, width: 240, height: 20))
        func values(_ text: String) -> [String] {
            let next = ScanLine(text, confidence: 0.99, box: CGRect(x: 20, y: 75, width: CGFloat(text.count * 12), height: 20))
            return NumberParser.extract([head, next], lineBreaks: true, imageBounds: bounds)
                .candidates.filter { $0.kind == .virtual }.map(\.value)
        }

        for note in ["若无法接通，请将订单号短信发至“1", "短信发至1", "备注：1"] {
            XCTAssertEqual(values(note), ["13800138000转821"], note)
        }
        XCTAssertEqual(values(" 1 "), ["13800138000转8211"])
        XCTAssertEqual(values("0"), ["13800138000转8210"])
    }

    func testVirtualLastDigitWrapAndReadableTruncatedTail() throws {
        let b=CGRect(x:20,y:50,width:240,height:20)
        let line=ScanLine("13800138000转565",confidence:0.99,box:b)
        let tail=ScanLine("5",confidence:0.99,box:CGRect(x:20,y:80,width:20,height:20))
        let full=NumberParser.extract([line,tail],lineBreaks:true,imageBounds:bounds)
        XCTAssertEqual(full.candidates.map(\.value),["13800138000转5655"])
        let disabled=NumberParser.extract([line,tail],lineBreaks:false,imageBounds:bounds)
        XCTAssertEqual(disabled.candidates.map(\.value),["13800138000转565"])
        let fallback=NumberParser.extract([line],lineBreaks:true,imageBounds:bounds,clippedBoxes:[b])
        XCTAssertTrue(fallback.fields[0].risks.isEmpty)
        XCTAssertEqual(frame(try ScanCore(settings:ScanSettings()),0,fallback)?.candidates[0].value,"13800138000转565")
        let privacy=ScanLine("159****4433",confidence:0.99,box:tail.box)
        XCTAssertEqual(NumberParser.extract([line,privacy],lineBreaks:true,imageBounds:bounds).candidates.filter{$0.kind != .privacy}.map(\.value),["13800138000转565"])
    }
    func testLabeledVirtualHasOneStableCandidateBeforeClippingAndVoting() throws {
        let b=CGRect(x:0,y:8,width:280,height:80)
        let texts=["15643739495,752","话：15643739495,752","电话：15643739495,752","收件人：15643739495,752"]
        let c=core()
        for (n,text) in texts.enumerated() {
            let o=NumberParser.extract([ScanLine(text,confidence:0.99,box:b)],imageBounds:bounds,clippedBoxes:[b])
            XCTAssertEqual(o.fields[0].candidates.map(\.key),["virtual:15643739495转752"])
            XCTAssertTrue(o.fields[0].risks.isEmpty)
            let ticket=c.ticket(capturedMs:Double(n)*200);c.observeRisks(o,ticket:ticket,nowMs:Double(n)*200+20)
            let e=c.consume(o,ticket:ticket,nowMs:Double(n)*200+40)
            if n<2 { XCTAssertNil(e) }
            if n==2 { XCTAssertEqual(e?.candidates[0].value,"15643739495转752");XCTAssertNotNil(e.flatMap{c.deliver($0.id)}) }
            if n==3 { XCTAssertNil(e) }
        }
        let labeled=NumberParser.extract([ScanLine(texts[1],confidence:0.99,box:b)],imageBounds:bounds,clippedBoxes:[b])
        XCTAssertEqual(frame(try ScanCore(settings:ScanSettings()),0,labeled)?.method,"confidence")
    }
    func testPartialPrivacyTailCannotBecomeCompetingPhone() throws {
        let a=CGRect(x:0,y:3,width:847,height:219),b=CGRect(x:0,y:178,width:855,height:200)
        for text in ["机号码：191**296","机号码：191*296","机号码：191****2296"] {
            let o=NumberParser.extract([ScanLine("话：15643739495,752",confidence:0.99,box:a),ScanLine(text,confidence:0.93,box:b)],lineBreaks:true,imageBounds:CGRect(x:0,y:0,width:876,height:378),clippedBoxes:[a,b])
            XCTAssertTrue(o.fields[1].privacyOnly)
            let c=try ScanCore(settings:ScanSettings());var values:[String]=[]
            for n in 0..<3 { let t=c.ticket(capturedMs:Double(n)*200);c.observeRisks(o,ticket:t,nowMs:Double(n)*200+20)
                if let e=c.consume(o,ticket:t,nowMs:Double(n)*200+40),let delivered=c.deliver(e.id){values+=delivered.candidates.map(\.value)}
            }
            XCTAssertEqual(values,["15643739495转752"])
        }
    }
    func testWrappedPhoneCompletesPreviouslyClippedPrefix() {
        let a=CGRect(x:0,y:0,width:300,height:40),b=CGRect(x:0,y:43,width:50,height:40),image=CGRect(x:0,y:0,width:320,height:83)
        let line=ScanLine("手机:176-4359-26",confidence:0.99,box:a)
        let partial=NumberParser.extract([line],lineBreaks:true,imageBounds:image,clippedBoxes:[a])
        let full=NumberParser.extract([line,ScanLine("70",confidence:0.99,box:b)],lineBreaks:true,imageBounds:image,verticalClippedBoxes:[a,b])
        XCTAssertEqual(full.candidates.map(\.value),["17643592670"]);XCTAssertFalse(full.fields[0].interior)
        let c=core();XCTAssertNil(frame(c,0,partial));XCTAssertNil(frame(c,1,full));XCTAssertNil(frame(c,2,full));XCTAssertEqual(frame(c,3,full)?.candidates[0].value,"17643592670")
        XCTAssertTrue(NumberParser.extract([line,ScanLine("70",confidence:0.99,box:b)],lineBreaks:false,imageBounds:image).candidates.isEmpty)
    }

    func testIndependentPrivacyAloneBetweenFramesCannotPoisonMain() {
        for masked in ["138****8000", "159****4433"] {
            let main=ScanLine("13800138000_1234",confidence:0.90,box:CGRect(x:20,y:0,width:320,height:100))
            let privacy=ScanLine(masked,confidence:0.99,box:CGRect(x:20,y:75,width:250,height:100))
            let image=CGRect(x:0,y:0,width:360,height:200)
            func observation(_ lines:[ScanLine])->ScanObservation { NumberParser.extract(lines,lineBreaks:true,imageBounds:image) }
            let c=core();var delivered:[String]=[]
            let sequence=[observation([main,privacy]),observation([privacy])]+Array(repeating:observation([main,privacy]),count:4)
            for (n,o) in sequence.enumerated() {
                let time=Double(n)*200,t=c.ticket(capturedMs:time)
                c.observeRisks(o,ticket:t,nowMs:time+20)
                if let e=c.consume(o,ticket:t,nowMs:time+40),let value=c.deliver(e.id) { delivered+=value.candidates.map(\.value) }
            }
            XCTAssertEqual(delivered,["13800138000转1234"],masked)
        }
    }

    func testMovingUnrelatedPrivacyIntoOldPositionCannotPoisonMain() {
        for masked in ["139****8000","138****1234","1******1234","*******1234","138斗米关大1234"] {
            let c=core();var delivered:[String]=[]
            let sequence=[parse("13800138000转321"),parse(masked)]+Array(repeating:parse("13800138000转321"),count:4)
            for (n,o) in sequence.enumerated() {
                let time=Double(n)*200,t=c.ticket(capturedMs:time);c.observeRisks(o,ticket:t,nowMs:time+20)
                if let e=c.consume(o,ticket:t,nowMs:time+40),let value=c.deliver(e.id) { delivered+=value.candidates.map(\.value) }
            }
            XCTAssertEqual(delivered,["13800138000转321"],masked)
        }
    }
    func testMaskedNamesAreNotPhonePrivacyFields() {
        for name in ["余**","曹**","客人：耗**","姓名：王**","美团拼好饭#2元**"] {
            XCTAssertTrue(parse(name).fields.isEmpty,name)
        }
        for masked in ["1^_^1234","*******1234","138斗米关大8000"] { XCTAssertTrue(parse(masked).fields.first?.privacyOnly == true,masked) }
    }

}
