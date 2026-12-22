import XCTest
import UIKit
import CoreMedia
@testable import SmartScanner

final class Tests: XCTestCase {

    func testPerformanceLogUsesNumericAllowlist() {
        let line = ImageDetector.frameLog(["phone": "13900000000", "lineCount": 2, "recMs": "private",
                                           "values": ["private"], "localRetryMs": 12.4],
                                          frame: 8, decision: "frameTooOld", candidates: 0)
        XCTAssertTrue(line.contains("decision=frameTooOld"))
        XCTAssertTrue(line.contains("localRetryMs=12"))
        XCTAssertFalse(line.contains("13900000000"))
        XCTAssertFalse(line.contains("private"))
    }

    // 用真实帧时钟经过 ImageDetector 入队、OCR、计票、回调。测试图片仅从沙盒读取。
    @MainActor func testPhoneEfficiencyWhenProvided() async throws {
        let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("phone-perf")
        let manifest = folder.appendingPathComponent("manifest.json")
        guard FileManager.default.fileExists(atPath: manifest.path) else { throw XCTSkip("No performance fixtures") }
        let rows = try JSONDecoder().decode([[String:String]].self, from: Data(contentsOf: manifest))
        XCTAssertFalse(rows.isEmpty)
        let config = ScanConfiguration()
        config.scenario = .phoneOrVirtual
        config.ocrEngine = .ppocr
        config.phoneLineBreaks = true
        config.extensionLineBreaks = true
        let detector = ImageDetector(configuration: config)
        XCTAssertNil(detector.onPerformanceLog)
        defer { detector.releaseResources() }
        let context = CIContext()
        var last = 0.0
        for (index,row) in rows.enumerated() {
            detector.rescanCurrentTarget()
            let file = folder.appendingPathComponent(try XCTUnwrap(row["file"]))
            let image = try XCTUnwrap(UIImage(contentsOfFile: file.path)?.cgImage)
            let expected = try XCTUnwrap(row["expected"])
            let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
            let region = CGRect(x: 0, y: Int(row["top"] ?? "") ?? 0, width: image.width,
                                height: Int(row["height"] ?? "") ?? image.height)
            var buffer: CVPixelBuffer?
            let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary
            XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, image.width, image.height,
                kCVPixelFormatType_32BGRA, attributes, &buffer), kCVReturnSuccess)
            let pixel = try XCTUnwrap(buffer)
            context.render(CIImage(cgImage: image), to: pixel)
            var desc: CMVideoFormatDescription?
            XCTAssertEqual(CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, pixel, &desc), noErr)
            let format = try XCTUnwrap(desc)
            var result: String?
            var logs = [String]()
            detector.completion { result = $0.virtualNumber ?? $0.phone }
            detector.onPerformanceLog = { logs.append($0) }
            let now = { ProcessInfo.processInfo.systemUptime }
            let start = now()
            for _ in 0..<4 {
                // 真机热状态可能提高实际帧间隔，换样本时限频也不会重置。
                let interval = detector.diagnosticSnapshot["intervalMs"] as? Double ?? config.recognitionIntervalMs
                let delay = last + (interval + 1) / 1000 - now()
                if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay * 1e9)) }
                let oldCount = logs.count
                let drops = detector.diagnosticSnapshot["intervalDrops"] as? Int
                last = now()
                var timing = CMSampleTimingInfo(duration: kCMTimeInvalid,
                    presentationTimeStamp: CMTime(seconds: last, preferredTimescale: 60000), decodeTimeStamp: kCMTimeInvalid)
                var sample: CMSampleBuffer?
                XCTAssertEqual(CMSampleBufferCreateReadyWithImageBuffer(kCFAllocatorDefault, pixel, format, &timing, &sample), noErr)
                detector.recognize(sampleBuffer: try XCTUnwrap(sample), regionRect: region, previewRegion: bounds)
                while logs.count == oldCount && now() - last < 15 {
                    if detector.diagnosticSnapshot["intervalDrops"] as? Int != drops { break }
                    try await Task.sleep(nanoseconds: 2_000_000)
                }
                if detector.diagnosticSnapshot["intervalDrops"] as? Int != drops { continue }
                guard logs.count > oldCount else { XCTFail("No frame diagnostic for case \(index+1)"); break }
                if logs.last?.contains("decision=pending") == true {
                    while result == nil && now() - last < 15 { try await Task.sleep(nanoseconds: 2_000_000) }
                }
                if result != nil || logs.last?.contains("frameTooOld") == true { break }
            }
            let elapsed = Int((now()-start)*1000)
            for line in logs {
                XCTAssertFalse(line.contains(expected))
                print("sample=\(index+1) \(line)")
            }
            print("PerfCase \(index+1) matched=\(result == expected) delivered=\(result != nil) elapsedMs=\(elapsed)")
            XCTAssertTrue(logs.contains { $0.contains("phase=frame") }, "No frame for case \(index+1)")
            if row["partial"] == "true" { XCTAssertTrue(result == nil, "Unexpected partial result for case \(index+1)") }
            else { XCTAssertTrue(result == expected, "Unexpected result for case \(index+1)") }
            XCTAssertEqual(logs.filter { $0.contains("phase=delivery") }.count, result == nil ? 0 : 1)
        }
    }

    func testPhoneOrVirtualIntervalAndConfirmations() throws {
        let config = ScanConfiguration()
        config.scenario = .phoneOrVirtual
        for engine in [OcrEngine.ppocr, .mlkit] {
            config.ocrEngine = engine
            let settings = try config.snapshot(providesTextConfidence: engine == .ppocr)
            XCTAssertEqual(settings.intervalMs, 80)
            XCTAssertEqual(settings.hits(.phone), 3)
            XCTAssertEqual(settings.hits(.virtual), 3)
        }
        let copy = try XCTUnwrap(config.copy() as? ScanConfiguration)
        XCTAssertEqual(copy.recognitionIntervalMs, 80)
        copy.scenario = .contact
        XCTAssertEqual(copy.recognitionIntervalMs, 200)
        copy.recognitionIntervalMs = 140
        copy.scenario = .phoneOrVirtual
        XCTAssertEqual(try copy.snapshot(providesTextConfidence: false).intervalMs, 140)
    }

    func testOrderNumberDefaultsAndOverrides() throws {
        let config = ScanConfiguration()
        config.scenario = .orderNumber
        config.barcodeEngine = .mlkit
        let copy = try XCTUnwrap(config.copy() as? ScanConfiguration)
        let settings = try copy.snapshot(providesTextConfidence: true)
        XCTAssertEqual(settings.intervalMs, 80)
        func firstFrame(_ codes: [String]) throws -> String? {
            let core = try ScanCore(settings: settings)
            let input = ScanObservation(candidates: codes.map {
                ScanCandidate(kind: .barcode, value: $0, confidence: 1, direct: false)
            })
            let event = core.consume(input, ticket: core.ticket(capturedMs: 0), nowMs: 50)
            return event?.candidates.first?.value
        }
        XCTAssertNil(try firstFrame(["12345"]))
        XCTAssertEqual(try firstFrame(["12345", "ABC123"]), "ABC123")
        XCTAssertEqual(try firstFrame(["ABC123", "ABC123"]), "ABC123")
        XCTAssertNil(try firstFrame(["ABC123", "ABC456"]))

        copy.scenario = .orderAndContact
        copy.ocrEngine = .mlkit
        let mixed = try copy.snapshot(providesTextConfidence: false)
        XCTAssertEqual(mixed.intervalMs, 200)
        XCTAssertNil(mixed.orderNumberPattern)
        config.recognitionIntervalMs = 150
        config.orderNumberPattern = "SS[0-9]{3}"
        let custom = try XCTUnwrap(config.copy() as? ScanConfiguration)
        let overridden = try custom.snapshot(providesTextConfidence: true)
        XCTAssertEqual(overridden.intervalMs, 150)
        XCTAssertEqual(overridden.orderNumberPattern, config.orderNumberPattern)
    }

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
    @MainActor func testExplicitEnginesAndAvailability() {
        let config = ScanConfiguration()
        config.scenario = .orderAndContact
        config.ocrEngine = .ppocr
        XCTAssertEqual(ImageDetector(configuration: config).lastError?.domain, "SmartScanner.Configuration")
        config.barcodeEngine = .vision
        XCTAssertNil(ImageDetector(configuration: config).lastError)
        config.barcodeEngine = .mlkit
        let expected = FrameRecognizer(ocr: .ppocr, barcode: .mlkit).availabilityError?.domain
        XCTAssertEqual(ImageDetector(configuration: config).lastError?.domain, expected)
    }

    func testMissingTextConfidenceUsesVotes() throws {
        let config = ScanConfiguration()
        config.scenario = .contact
        config.ocrEngine = .mlkit
        config.minimumConfirmations = 2
        let settings = try config.snapshot(providesTextConfidence: false)
        let core = try ScanCore(settings: settings)
        let observation = NumberParser.extract([ScanLine("13800138000", confidence: 0)])
        let still = try XCTUnwrap(ScanCore.recognizeStill(observation, settings: settings))
        XCTAssertEqual(still.candidates.first?.value, "13800138000")
        XCTAssertEqual(still.method, "singleImage")
        XCTAssertNil(core.consume(observation, ticket: core.ticket(capturedMs: 0), nowMs: 20))
        let event = core.consume(observation, ticket: core.ticket(capturedMs: 200), nowMs: 220)
        XCTAssertEqual(event?.hits, 2)
        XCTAssertEqual(event?.method, "votes")
    }

    func testLiveMixedScanUsesPreviewForCodeAndNumberBoxForText() async throws {
        final class Text: TextBackend {
            let providesConfidence = true
            let supportsLocalRefinement = false
            let metrics: [String: Double] = [:]
            func recognize(_ image: CGImage) async throws -> [ScanLine] {
                XCTAssertEqual(image.width, 240)
                XCTAssertEqual(image.height, 80)
                return [ScanLine("13800138000", confidence: 0.99, box: CGRect(x: 8, y: 12, width: 170, height: 28))]
            }
            func release() {}
        }
        final class Code: CodeBackend {
            func decode(_ image: CGImage, options: DetecteOptions) throws -> [ScanCandidate] {
                XCTAssertEqual(image.width, 300)
                XCTAssertEqual(image.height, 520)
                return [ScanCandidate(kind: .barcode, value: "SS123456789", confidence: 1, direct: false,
                                      box: CGRect(x: 15, y: 400, width: 200, height: 20), barcodeFormat: "CODE_128")]
            }
        }

        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 360, 640, kCVPixelFormatType_32BGRA, nil, &buffer), kCVReturnSuccess)
        let pixel = try XCTUnwrap(buffer)
        let extent = CGRect(x: 0, y: 0, width: 360, height: 640)
        CIContext().render(CIImage(color: .white).cropped(to: extent), to: pixel)
        var description: CMVideoFormatDescription?
        XCTAssertEqual(CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, pixel, &description), noErr)
        var timing = CMSampleTimingInfo(duration: kCMTimeInvalid, presentationTimeStamp: kCMTimeZero, decodeTimeStamp: kCMTimeInvalid)
        var sample: CMSampleBuffer?
        XCTAssertEqual(CMSampleBufferCreateReadyWithImageBuffer(kCFAllocatorDefault, pixel,
                      try XCTUnwrap(description), &timing, &sample), noErr)

        let config = ScanConfiguration()
        config.scenario = .orderAndContact
        config.ocrEngine = .ppocr
        config.barcodeEngine = .vision
        config.highConfidenceThreshold = 1
        config.minimumConfirmations = 2
        let settings = try config.snapshot(providesTextConfidence: true)
        let recognizer = FrameRecognizer(text: Text(), codes: Code())
        let (observation, _, _, _) = try await recognizer.scan(try XCTUnwrap(sample),
            region: CGRect(x: 60, y: 100, width: 240, height: 80),
            previewRegion: CGRect(x: 30, y: 40, width: 300, height: 520),
            options: config.options, settings: settings)
        let barcode = try XCTUnwrap(observation.candidates.first { $0.kind == .barcode })
        XCTAssertEqual(barcode.box, CGRect(x: -15, y: 340, width: 200, height: 20))
        XCTAssertFalse(observation.imageBounds.intersects(barcode.box))
        let core = try ScanCore(settings: settings)
        XCTAssertNil(core.consume(ScanObservation(candidates: [barcode]), ticket: core.ticket(capturedMs: 0), nowMs: 10))
        XCTAssertNil(core.consume(observation, ticket: core.ticket(capturedMs: 200), nowMs: 210))
        let event = core.consume(observation, ticket: core.ticket(capturedMs: 400), nowMs: 410)
        XCTAssertEqual(event?.candidates.map(\.value), ["13800138000", "SS123456789"])
    }

    func testStaticContactUsesSingleImageWithBundledEngines() async throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        for engine in [OcrEngine.ppocr, .mlkit] {
            if FrameRecognizer(ocr: engine, barcode: .disabled).availabilityError != nil { continue }
            let config = ScanConfiguration()
            config.scenario = .contact
            config.ocrEngine = engine
            let text = engine == .mlkit ? "13800138000" : "138****8000"
            let size = CGSize(width: 1024, height: 160)
            let image = UIGraphicsImageRenderer(size: size, format: format).image { renderer in
                UIColor.white.setFill()
                renderer.fill(CGRect(origin: .zero, size: size))
                (text as NSString).draw(at: CGPoint(x: 24, y: 24),
                    withAttributes: [.font: UIFont.systemFont(ofSize: 72), .foregroundColor: UIColor.black])
            }
            let result = try await ImageDetector.recognize(image: image, configuration: config)
            XCTAssertEqual(result?.phoneNo(), text)
            XCTAssertEqual(result?.confidenceAvailable, engine == .ppocr)
            XCTAssertEqual(result?.confirmationCount, 1)
            XCTAssertEqual(result?.confirmationMethod, "singleImage")
        }
    }

    func testStaticImageUsesVisionAndReturnsCodeFormat() async throws {
        let filter = try XCTUnwrap(CIFilter(name: "CIQRCodeGenerator"))
        filter.setValue(Data("smartscanner-vision".utf8), forKey: "inputMessage")
        let ci = try XCTUnwrap(filter.outputImage).transformed(by: CGAffineTransform(scaleX: 12, y: 12))
        let code = try XCTUnwrap(CIContext().createCGImage(ci, from: ci.extent))
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        let size = CGSize(width: code.width+80, height: code.height+80)
        let image = UIGraphicsImageRenderer(size: size, format: format).image { renderer in
            UIColor.white.setFill()
            renderer.fill(CGRect(origin: .zero, size: size))
            UIImage(cgImage: code).draw(at: CGPoint(x: 40, y: 40))
        }
        let config = ScanConfiguration()
        config.barcodeEngine = .vision
        let result: DetectResult?
        do { result = try await ImageDetector.recognize(image: image, configuration: config) }
        catch {
            #if targetEnvironment(simulator)
            let underlying = error as NSError
            if String(describing: error).contains("PortraitFilters.cifilter/Contents/PkgInfo")
                || (underlying.domain == "com.apple.Vision" && underlying.code == 9) {
                throw XCTSkip("The iOS simulator runtime is missing the Vision/CoreImage framework resource")
            }
            #endif
            throw error
        }
        XCTAssertEqual(result?.qrcode, "smartscanner-vision")
        XCTAssertEqual(result?.barcodeFormat, "QR_CODE")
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
        XCTAssertEqual(ScanImageAnalysis.analyze(lines,image:image.cgImage!,lineBreaks:true,phoneLineBreaks:nil,extensionLineBreaks:nil).candidates.map(\.value),["18379957195"],"OCR: \(output.results.map(\.text))")
    }

    func testClearSingleLineDoesNotRunRecovery() async throws {
        let engine = FrameRecognizer(ocr: .ppocr, barcode: .disabled)
        let config = ScanConfiguration()
        config.scenario = .phoneOrVirtual
        config.ocrEngine = .ppocr
        config.phoneLineBreaks = true
        config.extensionLineBreaks = true
        let settings = try config.snapshot(providesTextConfidence: true)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        for text in ["13800138000", "13900139000转1234", "138****8000"] {
            let image = UIGraphicsImageRenderer(size: CGSize(width: 1024, height: 160), format: format).image { ctx in
                UIColor.white.setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: 1024, height: 160))
                (text as NSString).draw(at: CGPoint(x: 24, y: 24), withAttributes: [.font: UIFont.systemFont(ofSize: 72)])
            }
            let o = try await engine.recognize(XCTUnwrap(image.cgImage), options: config.options, settings: settings)
            XCTAssertNil(engine.performanceMetrics["lineRetryCount"])
            XCTAssertNil(engine.performanceMetrics["alignedRows"])
            let result = try ScanCore.recognizeStill(o, settings: settings)
            XCTAssertEqual(result?.candidates.first?.value, text.contains("*") ? nil : text)
        }
    }

    // Optional private development corpus, injected into the simulator app's Documents/replay.
    // Receipt images are intentionally excluded from the source repository.
    // 本地样本通过测试环境注入，仓库和测试日志不保存面单或完整号码。
    func testPhoneOrVirtualReplayWhenProvided() async throws {
        guard let path = ProcessInfo.processInfo.environment["SMARTSCANNER_PHONE_MANIFEST"] else {
            throw XCTSkip("No private phone corpus injected")
        }
        let rows = try JSONDecoder().decode([[String: String]].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        let config = ScanConfiguration()
        config.scenario = .phoneOrVirtual
        config.ocrEngine = .ppocr
        config.phoneLineBreaks = true
        config.extensionLineBreaks = true
        let settings = try config.snapshot(providesTextConfidence: true)
        let engine = FrameRecognizer(ocr: .ppocr, barcode: .disabled)
        for (index, row) in rows.enumerated() {
            let image = try XCTUnwrap(UIImage(contentsOfFile: try XCTUnwrap(row["file"]))?.cgImage)
            let observation = try await engine.recognize(image, options: config.options, settings: settings)
            let core = try ScanCore(settings: settings)
            var output: ScanEvent?
            for frame in 0..<3 {
                let time = Double(frame) * settings.intervalMs
                let ticket = core.ticket(capturedMs: time)
                core.observeRisks(observation, ticket: ticket, nowMs: time + 20)
                if let event = core.consume(observation, ticket: ticket, nowMs: time + 40) {
                    output = core.deliver(event.id)
                    break
                }
            }
            let value = output?.candidates.first?.value
            let expected = try XCTUnwrap(row["expected"])
            let method = output?.method ?? "none"
            print("Phone replay \(index + 1) match=\(value == expected) method=\(method) retry=\(engine.performanceMetrics["lineRetryCount"] ?? 0)")
            XCTAssertTrue(value == expected, "Unexpected number for sample \(index + 1)")
            if row["confirm"] == "true" { XCTAssertEqual(method, "votes") }
        }
    }

    func testReceiptReplayWhenProvided() async throws {
        let root=FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0].appendingPathComponent("replay")
        guard FileManager.default.fileExists(atPath:root.appendingPathComponent("manifest.json").path) else { throw XCTSkip("No private receipt corpus injected") }
        let manifest=try JSONSerialization.jsonObject(with:Data(contentsOf:root.appendingPathComponent("manifest.json"))) as! [[String:String]]
        let manager=ORTSessionManager();try await manager.loadModels();let engine=try OCREngine(sessionManager:manager)
        var params=OCRRuntimeParams.noOverrides;params.textDetLimitSideLen=640;params.textDetLimitType="max";params.textRecBatchSize=1;params.textRecScoreThresh=0.5
        var reports:[[String:Any]]=[]
        for row in manifest {
            let image=UIImage(contentsOfFile:root.appendingPathComponent(row["file"]!).path)!.cgImage!
            let output=try await engine.run(image,params:params)
            let lines=output.results.map { r -> ScanLine in
                let xs=r.polygon.map{CGFloat($0[0])},ys=r.polygon.map{CGFloat($0[1])}
                return ScanLine(r.text,confidence:Double(r.confidence),box:CGRect(x:xs.min()!,y:ys.min()!,width:xs.max()!-xs.min()!,height:ys.max()!-ys.min()!))
            }
            let observation=ScanImageAnalysis.analyze(lines,image:image,lineBreaks:true,phoneLineBreaks:nil,extensionLineBreaks:nil)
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
