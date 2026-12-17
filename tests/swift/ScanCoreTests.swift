import XCTest
@testable import SmartScannerRules
final class ScanCoreTests: XCTestCase {
    func core(_ configure: (inout ScanSettings)->Void = { _ in }) throws -> ScanCore { var s = ScanSettings(); s.kinds = [.phone]; configure(&s); return try ScanCore(settings:s) }
    func observation(_ value: String = "13800138000", score: Double = 0.9, direct: Bool = true) -> ScanObservation { ScanObservation(candidates:[ScanCandidate(kind:.phone,value:value,confidence:score,direct:direct)]) }
    @discardableResult func frame(_ c:ScanCore,_ time:Double,_ o:ScanObservation? = nil, latency:Double = 50) -> ScanEvent? { let t = c.ticket(capturedMs:time); return c.consume(o ?? observation(), ticket:t, nowMs:time+latency) }
    func testSharedNumberFixtures() throws {
        let root = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
        let rows = try JSONSerialization.jsonObject(with:Data(contentsOf:root.appendingPathComponent("Fixtures/numbers.json"))) as! [[String:Any]]
        for row in rows {
            let parsed = NumberParser.extract([ScanLine(row["text"] as! String,confidence:0.99)]).candidates
            if let kind = row["kind"] as? String {
                let c = parsed.first { $0.kind.rawValue == kind && $0.value == row["value"] as! String }
                XCTAssertNotNil(c,"\(row)"); XCTAssertEqual(c?.direct,row["direct"] as? Bool,"\(row)")
            } else { XCTAssertTrue(parsed.isEmpty,"\(row)") }
        }
    }
    func testStrictThresholdAndQuality() throws {
        let c = try core(); XCTAssertNil(frame(c,0,observation(score:0.95)))
        XCTAssertNotNil(frame(try core(),0,observation(score:0.951)))
        let low = try core(); for n in 0..<10 { XCTAssertNil(frame(low,Double(n)*200,observation(score:0.49))) }
    }
    func testDuplicateFrameAndDifferentFrameVotes() throws {
        let c = try core { $0.minimumConfirmations = 2 }; let t = c.ticket(capturedMs:0)
        XCTAssertNil(c.consume(observation(),ticket:t,nowMs:50)); XCTAssertNil(c.consume(observation(),ticket:t,nowMs:60))
        XCTAssertNotNil(frame(c,200))
    }
    func testAdaptiveSevenHundredMs() throws {
        let c = try core(); XCTAssertNil(frame(c,0,latency:700)); XCTAssertNil(frame(c,700,latency:700)); XCTAssertNotNil(frame(c,1400,latency:700))
        XCTAssertGreaterThan(c.effectiveWindowMs,2000)
        XCTAssertNil(frame(try core(),0,observation(score:0.99),latency:2100))
        let slow = try core { $0.minimumConfirmations = 10 }; _ = frame(slow,0,latency:700); XCTAssertEqual(slow.processingLimited,"windowInsufficient")
    }
    func testPendingCancellationAndDeliveredSuppression() throws {
        let c = try core(); let a = frame(c,0,observation(score:0.99))!
        c.invalidate(); XCTAssertNil(c.deliver(a.id))
        let again = frame(c,200,observation(score:0.99))!; XCTAssertNotNil(c.deliver(again.id))
        c.invalidate(); XCTAssertNil(frame(c,400,observation(score:0.99)))
        let b = frame(c,600,observation("13900139000",score:0.99))!; c.cancel(b.id)
        XCTAssertNil(frame(c,800,observation(score:0.99)))
        let b2 = frame(c,1000,observation("13900139000",score:0.99))!; _ = c.deliver(b2.id)
        XCTAssertNotNil(frame(c,1200,observation(score:0.99)))
    }
    func testSingleShotCommitsOnlyOnDelivery() throws {
        let c = try core { $0.mode = .singleShot }; let e = frame(c,0,observation(score:0.99))!
        XCTAssertFalse(c.completed); c.invalidate(); XCTAssertFalse(c.completed)
        let next = frame(c,200,observation(score:0.99))!; _ = c.deliver(next.id); XCTAssertTrue(c.completed); XCTAssertNil(c.deliver(e.id))
    }
    func testGenerationAndAmbiguity() throws {
        let c = try core(); let old = c.ticket(capturedMs:0); c.invalidate()
        XCTAssertNil(c.consume(observation(score:0.99),ticket:old,nowMs:10))
        let mixed = ScanObservation(candidates: observation(score:0.99).candidates+observation("13900139000",score:0.99).candidates)
        XCTAssertNil(frame(c,200,mixed)); XCTAssertEqual(c.processingLimited,"multipleTargets")
    }
    func testVirtualHintClearThenPhoneDirect() throws {
        let c = try core { $0.kinds = [.phone,.virtual] }
        let hint = ScanObservation(candidates:observation(score:0.99).candidates,extensionBases:["13800138000"])
        XCTAssertNil(frame(c,0,hint)); for n in 1...3 { XCTAssertNil(frame(c,Double(n)*200,observation(score:0.99))) }
        XCTAssertEqual(frame(c,800,observation(score:0.99))?.method,"confidence")
    }
    func testExplicitVisualDeparture() throws {
        let c = try core(); _ = c.deliver(frame(c,0,observation(score:0.99))!.id)
        for n in 1...10 { XCTAssertNil(frame(c,Double(n)*200,ScanObservation(candidates:[]))) }
        XCTAssertNil(frame(c,2200,observation(score:0.99)))
        _ = frame(c,2250,ScanObservation(candidates:[],sceneChanged:true))
        _ = frame(c,2300,ScanObservation(candidates:[]))
        for t in [2400.0,2800,3200] { _ = frame(c,t,ScanObservation(candidates:[],sceneChanged:true)) }
        XCTAssertNotNil(frame(c,3400,observation(score:0.99)))
    }
    func testSharedTimelines() throws {
        let root = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
        let rows = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("Fixtures/timelines.json"))) as! [[String:Any]]
        for r in rows {
            let c = try core { s in s.minimumConfirmations = r["hits"] as? Int ?? 3; s.maxWindowMs = r["maxWindow"] as? Double ?? 6000 }
            let captures = r["captures"] as! [Double], latency = r["latencies"] as! [Double], scores = r["scores"] as! [Double]
            var emitted: [Int] = []
            for i in captures.indices {
                let parsed = NumberParser.extract([ScanLine(r["text"] as? String ?? "13800138000",confidence:scores[i])])
                if let e = frame(c,captures[i],parsed,latency:latency[i]) { _ = c.deliver(e.id); emitted.append(i) }
            }
            XCTAssertEqual(emitted,r["events"] as! [Int],r["name"] as! String)
        }
    }
    func testBoundedLongReplayAndExpiry() throws {
        let c = try core()
        for i in 0..<10000 {
            if let e = frame(c,Double(i)*200,observation(String(format:"138%08d",i),score:0.99)) { _ = c.deliver(e.id) }
            XCTAssertLessThanOrEqual(c.candidateCount,32); XCTAssertLessThanOrEqual(c.pendingCount,16)
        }
        let low = try core(); _ = frame(low,0); low.cleanup(nowMs:7000); XCTAssertEqual(low.candidateCount,0)
    }
    func testSecretSheetRequiresCoObservationAndBothVotes() throws {
        let c = try core { s in s.kinds = [.phone,.privacy,.barcode]; s.requiresOrderNumber = true }
        let number = [ScanCandidate(kind: .phone, value: "13800138000", confidence: 0.9, direct: true,
                                    box: CGRect(x: 20, y: 20, width: 120, height: 20))]
        let code = ScanCandidate(kind: .barcode, value: "TEST-LABEL", confidence: 1, direct: false,
                                 box: CGRect(x: 10, y: 80, width: 180, height: 50))
        XCTAssertNil(frame(c,0,ScanObservation(candidates:number)))
        XCTAssertNil(frame(c,200,ScanObservation(candidates:[code])))
        for i in 2...3 { XCTAssertNil(frame(c,Double(i)*200,ScanObservation(candidates:number+[code]))) }
        XCTAssertEqual(frame(c,800,ScanObservation(candidates:number+[code]))?.candidates.count,2)
    }
    func testAspectFillCoordinates() {
        let region = CGRect(x:20,y:100,width:160,height:50)
        let result = PreviewGeometry.imageRect(region:region,preview:CGSize(width:200,height:400),image:CGSize(width:720,height:1280))
        XCTAssertEqual(result.minX,104,accuracy:0.0001); XCTAssertEqual(result.minY,320,accuracy:0.0001)
        XCTAssertEqual(result.width,512,accuracy:0.0001); XCTAssertEqual(result.height,160,accuracy:0.0001)
        let wide = PreviewGeometry.imageRect(region:CGRect(x:100,y:20,width:200,height:80),preview:CGSize(width:400,height:200),image:CGSize(width:720,height:1280))
        XCTAssertEqual(wide.minX,180,accuracy:0.0001); XCTAssertEqual(wide.minY,496,accuracy:0.0001)
        XCTAssertTrue(PreviewGeometry.imageRect(region:region,preview:.zero,image:CGSize(width:720,height:1280)).isEmpty)
    }
    func testConfigurationRejectsImpossibleAndNonFinite() throws {
        XCTAssertThrowsError(try core { $0.minimumConfirmations = 1 })
        XCTAssertThrowsError(try core { $0.maxWindowMs = .infinity })
        XCTAssertThrowsError(try core { $0.minimumConfirmations = 40 })
    }
    func testSharedRealtimeStates() throws {
        let root=URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
        let rows=try JSONSerialization.jsonObject(with:Data(contentsOf:root.appendingPathComponent("Fixtures/realtime-states.json"))) as! [[String:Any]]
        for row in rows {
            let c=try core { $0.kinds=[.phone,.virtual];$0.minimumConfirmations=row["confirmations"] as? Int ?? 3 }
            var indices:[Int]=[],values:[String]=[],hits:[Int]=[]
            for (n,f) in (row["frames"] as! [[String:Any]]).enumerated() {
                let time=f["time"] as? Double ?? Double(n)*200,b=f["box"] as? [Double] ?? [20,60,240,20]
                let text=f["text"] as! String
                let parsed=NumberParser.extract(text.isEmpty ? [] : [ScanLine(text,confidence:f["score"] as! Double,box:CGRect(x:b[0],y:b[1],width:b[2],height:b[3]))],lineBreaks:true,imageBounds:CGRect(x:0,y:0,width:300,height:240))
                let observation=parsed.withSceneChanged(f["depart"] as? Bool ?? false),ticket=c.ticket(capturedMs:time)
                c.observeRisks(observation,ticket:ticket,nowMs:time+20)
                if let e=c.consume(observation,ticket:ticket,nowMs:time+40),let delivered=c.deliver(e.id) { indices.append(n);values+=delivered.candidates.map(\.value);hits.append(delivered.hits) }
            }
            let name=row["name"] as! String
            XCTAssertEqual(indices,row["events"] as! [Int],name);XCTAssertEqual(values,row["values"] as! [String],name);XCTAssertEqual(hits,row["hits"] as! [Int],name)
        }
    }
    func testSharedSceneDepartures() throws {
        let root=URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
        let rows=try JSONSerialization.jsonObject(with:Data(contentsOf:root.appendingPathComponent("Fixtures/scene-departures.json"))) as! [[String:Any]]
        for row in rows {
            let c=try core { $0.kinds=[.phone,.virtual] };var indices:[Int]=[],values:[String]=[],hits:[Int]=[]
            for (n,f) in (row["frames"] as! [[String:Any]]).enumerated() {
                let time=f["time"] as? Double ?? Double(n)*200,now=time+(f["latency"] as? Double ?? 40),text=f["text"] as! String
                let observation=NumberParser.extract(text.isEmpty ? [] : [ScanLine(text,confidence:f["score"] as! Double,box:CGRect(x:20,y:60,width:240,height:20))],lineBreaks:true,imageBounds:CGRect(x:0,y:0,width:300,height:240))
                let scene=SceneFingerprint(values:Array(repeating:f["level"] as! Double,count:128)),ticket=c.ticket(capturedMs:time)
                c.observeRisks(observation,ticket:ticket,nowMs:now)
                if let e=c.consume(observation,ticket:ticket,nowMs:now,scene:scene) {
                    if f["cancel"] as? Bool == true { c.cancel(e.id) }
                    else if let delivered=c.deliver(e.id) { indices.append(n);values+=delivered.candidates.map(\.value);hits.append(delivered.hits) }
                }
            }
            let name=row["name"] as! String
            XCTAssertEqual(indices,row["events"] as! [Int],name);XCTAssertEqual(values,row["values"] as! [String],name);XCTAssertEqual(hits,row["hits"] as! [Int],name)
        }
    }
    func testInterleavedRawVotesAndPendingConflict() throws {
        let c=try core();XCTAssertNil(frame(c,0));XCTAssertNil(frame(c,200));XCTAssertNil(frame(c,400,observation("13900139000")))
        let pending=frame(c,600)!
        XCTAssertEqual(pending.hits,3)
        XCTAssertNil(frame(c,800,observation("13900139000")));XCTAssertNil(c.deliver(pending.id))
        XCTAssertNotNil(frame(c,1000,observation("13900139000")))
    }

}
