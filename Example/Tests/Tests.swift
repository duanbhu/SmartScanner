import XCTest
import UIKit
import CoreMedia
@testable import SmartScanner

final class Tests: XCTestCase {
    func testBundledONNXRecognizesThreeNumberKinds() async throws {
        let manager = ORTSessionManager()
        try await manager.loadModels()
        let engine = try OCREngine(sessionManager: manager)
        var params = OCRRuntimeParams.noOverrides
        params.textDetLimitSideLen = 640; params.textDetLimitType = "max"
        params.textRecBatchSize = 1; params.textRecScoreThresh = 0.5
        let fixtures: [(String, ScanKind, String)] = [
            ("13800138000", .phone, "13800138000"),
            ("13900139000转1234", .virtual, "13900139000转1234"),
            ("138****8000", .privacy, "138****8000")
        ]
        for (text, kind, value) in fixtures {
            let format = UIGraphicsImageRendererFormat(); format.scale = 1
            let image = UIGraphicsImageRenderer(size: CGSize(width: 1024,height: 160), format: format).image { ctx in
                UIColor.white.setFill(); ctx.fill(CGRect(x:0,y:0,width:1024,height:160))
                (text as NSString).draw(at: CGPoint(x:24,y:24),withAttributes:[.font:UIFont.systemFont(ofSize:72),.foregroundColor:UIColor.black])
            }
            let result = try await engine.run(image.cgImage!,params:params)
            let lines = result.results.map { ScanLine($0.text,confidence:Double($0.confidence)) }
            let candidates = NumberParser.extract(lines).candidates
            XCTAssertTrue(candidates.contains { $0.kind == kind && $0.value == value },"Expected \(kind); OCR: \(result.results.map(\.text))")
        }
    }
    func testLegacyAliasesAndConfiguration() {
        let options = DetecteOptions.virtualPhone
        for engine in [AppleEngine(options:options),PaddleEngine(options:options)] as [ONNXEngine] {
            let detector = ImageDetector(options:options,engines:engine)
            XCTAssertNil(detector.lastError)
            detector.releaseResources()
        }
        XCTAssertEqual(DetecteOptions.secretSheet.rawValue,14)
    }
    func testCallerSelectsBackendWithoutFallback() {
        let onnx = ImageDetector(options:.virtualPhone,engine:.onnx)
        XCTAssertNil(onnx.lastError)
        onnx.releaseResources()
        for backend in [GoogleEngine(options:.secretSheet),GoogleEngineUpgrade(options:.secretSheet)] {
            let detector = ImageDetector(options:.secretSheet,engines:backend)
            XCTAssertEqual(detector.lastError?.domain,backend.availabilityError?.domain)
            detector.reset(detecteOptions:.phoneNumber)
            detector.retry()
            XCTAssertEqual(detector.lastError?.domain,backend.availabilityError?.domain)
            detector.releaseResources()
        }
        let ambiguous = ImageDetector(options:.virtualPhone,engines:ONNXEngine(options:.virtualPhone),GoogleEngine(options:.virtualPhone))
        XCTAssertEqual(ambiguous.lastError?.domain,"SmartScanner.UnsupportedEngine")
        ambiguous.releaseResources()
    }
    func testGoogleUnknownConfidenceRequiresConfiguredFrames() throws {
        let config = ScanConfiguration();config.minimumConfirmations = 2
        config.minimumCandidateConfidence = 0.9;config.highConfidenceThreshold = 0.95
        let google = GoogleEngine(options:.phoneNumber)
        let settings = try google.settings(configuration:config,options:.phoneNumber)
        XCTAssertFalse(google.providesTextConfidence)
        XCTAssertEqual(settings.minimumConfidence,0)
        XCTAssertEqual(settings.highConfidence,1)
        let core = try ScanCore(settings:settings)
        let observation = NumberParser.extract([ScanLine("13800138000",confidence:0)])
        let first = core.ticket(capturedMs:0)
        XCTAssertNil(core.consume(observation,ticket:first,nowMs:20))
        let second = core.ticket(capturedMs:200)
        let event = try XCTUnwrap(core.consume(observation,ticket:second,nowMs:220))
        XCTAssertEqual(event.hits,2)
        XCTAssertNotEqual(event.method,"highConfidence")
        XCTAssertEqual(event.candidates.map(\.value),["13800138000"])
        let onnx = try ONNXEngine(options:.phoneNumber).settings(configuration:config,options:.phoneNumber)
        XCTAssertEqual(onnx.minimumConfidence,0.9)
        XCTAssertEqual(onnx.highConfidence,0.95)
        config.minimumConfirmations = 1
        XCTAssertThrowsError(try google.settings(configuration:config,options:.phoneNumber))
    }
    func testGoogleActualOCRAndConfirmation() async throws {
        let google = GoogleEngine(options:.phoneNumber)
        if let error = google.availabilityError { throw XCTSkip(error.localizedDescription) }
        let config = ScanConfiguration();config.minimumConfirmations = 2
        let core = try ScanCore(settings:google.settings(configuration:config,options:.phoneNumber))
        let format = UIGraphicsImageRendererFormat();format.scale = 1
        let image = UIGraphicsImageRenderer(size:CGSize(width:900,height:160),format:format).image { ctx in
            UIColor.white.setFill();ctx.fill(CGRect(x:0,y:0,width:900,height:160))
            ("13800138000" as NSString).draw(at:CGPoint(x:40,y:30),withAttributes:[.font:UIFont.systemFont(ofSize:64),.foregroundColor:UIColor.black])
        }
        let sample = try sampleBuffer(image)
        for index in 0..<2 {
            let output = try await google.scan(sample,region:.zero,options:.phoneNumber)
            XCTAssertTrue(output.0.candidates.contains { $0.kind == .phone && $0.value == "13800138000" },"ML Kit OCR: \(output.0.sourceLines.map(\.text))")
            XCTAssertTrue(output.0.sourceLines.allSatisfy { $0.confidence == 0 })
            let time = Double(index)*200
            let event = core.consume(output.0,ticket:core.ticket(capturedMs:time),nowMs:time+20,scene:output.3)
            if index == 0 { XCTAssertNil(event) }
            else { XCTAssertEqual(try XCTUnwrap(event).hits,2) }
        }
        google.releaseResources()
    }
    @MainActor func testGoogleActualBarcodeImageFromMainThread() throws {
        let google = GoogleEngine(options:.qrcode)
        if let error = google.availabilityError { throw XCTSkip(error.localizedDescription) }
        let filter = try XCTUnwrap(CIFilter(name:"CIQRCodeGenerator"))
        filter.setValue(Data("smartscanner-google-backend".utf8),forKey:"inputMessage")
        let ci = try XCTUnwrap(filter.outputImage).transformed(by:CGAffineTransform(scaleX:12,y:12))
        let cg = try XCTUnwrap(CIContext().createCGImage(ci,from:ci.extent))
        let format = UIGraphicsImageRendererFormat();format.scale = 1
        let image = UIGraphicsImageRenderer(size:CGSize(width:CGFloat(cg.width)+80,height:CGFloat(cg.height)+80),format:format).image { ctx in
            UIColor.white.setFill();ctx.fill(CGRect(x:0,y:0,width:cg.width+80,height:cg.height+80))
            UIImage(cgImage:cg).draw(at:CGPoint(x:40,y:40))
        }
        XCTAssertTrue(Thread.isMainThread)
        let completed = expectation(description:"ML Kit image result on main thread")
        completed.assertForOverFulfill = true
        var callReturned = false
        google.recognize(image:image) { result in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertTrue(callReturned,"图片识别应异步返回，不阻塞调用线程")
            XCTAssertEqual(result.qrcode,"smartscanner-google-backend")
            completed.fulfill()
        }
        callReturned = true
        wait(for:[completed],timeout:10)
        google.releaseResources()
    }
    @MainActor func testGoogleImageWithoutDependencyCompletesAsynchronously() throws {
        let google = GoogleEngine(options:.qrcode)
        guard google.availabilityError != nil else { throw XCTSkip("Google dependency is installed") }
        let completed = expectation(description:"Unavailable Google image completion")
        completed.assertForOverFulfill = true
        var callReturned = false
        google.recognize(image:UIImage()) { result in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertTrue(callReturned)
            XCTAssertNil(result.qrcode)
            completed.fulfill()
        }
        callReturned = true
        wait(for:[completed],timeout:5)
    }
    private func sampleBuffer(_ image:UIImage) throws -> CMSampleBuffer {
        let cg = try XCTUnwrap(image.cgImage)
        var pixel:CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault,cg.width,cg.height,kCVPixelFormatType_32BGRA,nil,&pixel),kCVReturnSuccess)
        let buffer = try XCTUnwrap(pixel)
        CIContext().render(CIImage(cgImage:cg),to:buffer)
        var format:CMVideoFormatDescription?
        XCTAssertEqual(CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault,buffer,&format),noErr)
        var timing = CMSampleTimingInfo(duration:kCMTimeInvalid,presentationTimeStamp:kCMTimeZero,decodeTimeStamp:kCMTimeInvalid)
        var sample:CMSampleBuffer?
        XCTAssertEqual(CMSampleBufferCreateReadyWithImageBuffer(kCFAllocatorDefault,buffer,try XCTUnwrap(format),&timing,&sample),noErr)
        return try XCTUnwrap(sample)
    }
    func testSessionConfigurationOverridesLegacyGlobals() {
        let legacy=DetectorConfig.shared
        let oldLineBreaks=legacy.isSupportLineBreaks,oldMinimum=legacy.virtualNumberMinimum
        defer { legacy.isSupportLineBreaks=oldLineBreaks;legacy.virtualNumberMinimum=oldMinimum }
        legacy.isSupportLineBreaks=true;legacy.virtualNumberMinimum=20
        let configuration=ScanConfiguration()
        XCTAssertFalse(configuration.snapshot(.virtualPhone).lineBreaks)
        XCTAssertEqual(configuration.snapshot(.virtualPhone).hits(.virtual),3)
        configuration.supportsLineBreaks=true;configuration.minimumConfirmations=2
        XCTAssertTrue(configuration.snapshot(.virtualPhone).lineBreaks)
        XCTAssertEqual(configuration.snapshot(.virtualPhone).hits(.virtual),2)
        configuration.virtualConfirmations=4
        XCTAssertEqual(configuration.snapshot(.virtualPhone).hits(.virtual),4)
        XCTAssertEqual(configuration.snapshot(.virtualPhone).hits(.phone),2)
        let copy=configuration.copy() as! ScanConfiguration
        configuration.supportsLineBreaks=false
        XCTAssertTrue(copy.snapshot(.virtualPhone).lineBreaks)
    }
    func testClippingUsesImageCoordinates() {
        let format=UIGraphicsImageRendererFormat();format.scale=1
        let image=UIGraphicsImageRenderer(size:CGSize(width:300,height:120),format:format).image { ctx in
            UIColor.white.setFill();ctx.fill(CGRect(x:0,y:0,width:300,height:120))
            UIColor.black.setFill();ctx.fill(CGRect(x:25,y:0,width:4,height:8))
        }
        let engine=ONNXEngine(options:.virtualPhone)
        let top=ScanLine("13800138000",confidence:0.99,box:CGRect(x:20,y:0,width:240,height:20))
        XCTAssertFalse(engine.analyze([top],image:image.cgImage!).fields[0].risks.contains(.clipped))
        let virtual=ScanLine("13800138000转1234",confidence:0.99,box:top.box)
        XCTAssertFalse(engine.analyze([virtual],image:image.cgImage!).fields[0].risks.contains(.clipped))
        let bottom=ScanLine("13800138000",confidence:0.99,box:CGRect(x:20,y:100,width:240,height:20))
        XCTAssertFalse(engine.analyze([bottom],image:image.cgImage!).fields[0].risks.contains(.clipped))
    }
    func testBundledONNXWrappedPhone() async throws {
        let manager=ORTSessionManager();try await manager.loadModels()
        let engine=try OCREngine(sessionManager:manager)
        var params=OCRRuntimeParams.noOverrides
        params.textDetLimitSideLen=640;params.textDetLimitType="max";params.textRecBatchSize=1;params.textRecScoreThresh=0.5
        let format=UIGraphicsImageRendererFormat();format.scale=1
        let image=UIGraphicsImageRenderer(size:CGSize(width:700,height:250),format:format).image { ctx in
            UIColor.white.setFill();ctx.fill(CGRect(x:0,y:0,width:700,height:250))
            for (index,text) in ["183-7995-7","195"].enumerated() {
                (text as NSString).draw(at:CGPoint(x:30,y:20+index*100),withAttributes:[.font:UIFont.systemFont(ofSize:64),.foregroundColor:UIColor.black])
            }
        }
        let output=try await engine.run(image.cgImage!,params:params)
        let lines=output.results.map { r -> ScanLine in
            let xs=r.polygon.map{CGFloat($0[0])},ys=r.polygon.map{CGFloat($0[1])}
            return ScanLine(r.text,confidence:Double(r.confidence),box:CGRect(x:xs.min()!,y:ys.min()!,width:xs.max()!-xs.min()!,height:ys.max()!-ys.min()!))
        }
        let parser=ONNXEngine(options:.virtualPhone);parser.lineBreaks=true
        XCTAssertEqual(parser.analyze(lines,image:image.cgImage!).candidates.map(\.value),["18379957195"],"OCR: \(output.results.map(\.text))")
    }

    // Optional private development corpus, injected into the simulator app's Documents/replay.
    // Receipt images are intentionally excluded from the source repository.
    func testReceiptReplayWhenProvided() async throws {
        let root=FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0].appendingPathComponent("replay")
        guard FileManager.default.fileExists(atPath:root.appendingPathComponent("manifest.json").path) else { throw XCTSkip("No private receipt corpus injected") }
        let manifest=try JSONSerialization.jsonObject(with:Data(contentsOf:root.appendingPathComponent("manifest.json"))) as! [[String:String]]
        let manager=ORTSessionManager();try await manager.loadModels();let engine=try OCREngine(sessionManager:manager)
        var params=OCRRuntimeParams.noOverrides;params.textDetLimitSideLen=640;params.textDetLimitType="max";params.textRecBatchSize=1;params.textRecScoreThresh=0.5
        let parser=ONNXEngine(options:.virtualPhone);parser.lineBreaks=true
        var reports:[[String:Any]]=[]
        for row in manifest {
            let image=UIImage(contentsOfFile:root.appendingPathComponent(row["file"]!).path)!.cgImage!
            let output=try await engine.run(image,params:params)
            let lines=output.results.map { r -> ScanLine in
                let xs=r.polygon.map{CGFloat($0[0])},ys=r.polygon.map{CGFloat($0[1])}
                return ScanLine(r.text,confidence:Double(r.confidence),box:CGRect(x:xs.min()!,y:ys.min()!,width:xs.max()!-xs.min()!,height:ys.max()!-ys.min()!))
            }
            let observation=parser.analyze(lines,image:image)
            let core=try ScanCore(settings:ScanSettings());var delivered:[String]=[]
            for index in 0..<3 {
                let time=Double(index)*200
                let ticket=core.ticket(capturedMs:time)
                core.observeRisks(observation,ticket:ticket,nowMs:time+20)
                if let event=core.consume(observation,ticket:ticket,nowMs:time+40),let result=core.deliver(event.id) { delivered+=result.candidates.map(\.value) }
            }
            let values=observation.candidates.filter{$0.kind != .privacy}.map(\.value)
            reports.append(["file":row["file"]!,"expected":row["expected"]!,"allowed":(row["allowed"] ?? row["expected"]!).components(separatedBy:"|"),"values":values,"delivered":delivered,"ocr":lines.map(\.text),"boxes":lines.map{[$0.box.minX,$0.box.minY,$0.box.width,$0.box.height]},"risks":observation.fields.map{$0.risks.map(\.rawValue)}])
        }
        try JSONSerialization.data(withJSONObject:reports,options:[.prettyPrinted,.sortedKeys]).write(to:root.appendingPathComponent("report.json"))
        for report in reports { let returned=report["delivered"] as! [String]; let allowed=report["allowed"] as! [String]; XCTAssertTrue(returned.count==1 && allowed.contains(returned[0]),"Receipt \(report["file"]!): \(report["ocr"]!) => \(report["values"]!)") }
    }

}
