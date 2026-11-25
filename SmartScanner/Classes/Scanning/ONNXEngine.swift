import UIKit
import CoreMedia
import Vision
import CryptoKit

/// CPU-only PP-OCRv6 backend. Vision is used exclusively for barcode decoding.
@objc(SmartScannerONNXEngine)
public class ONNXEngine: NSObject, DetecteEngineProtocol {
    var lineBreaks = false
    var phoneLineBreaks: Bool?
    var extensionLineBreaks: Bool?
    // 协调器保证串行推理，在 await 完成后才读取本帧指标。
    private(set) var performanceMetrics: [String: Double] = [:]
    private var options: DetecteOptions
    private let runtime = ONNXRuntime()
    private let context = CIContext(options: [.cacheIntermediates: false])
    public init(options: DetecteOptions) { self.options = options; super.init() }
    public func response(_ response: inout RecognitionResponse) {}
    public func reset(detecteOptions: DetecteOptions) { options = detecteOptions }
    public func releaseResources() { Task { await runtime.release() } }
    public func recognize(sampleBuffer: CMSampleBuffer, regionRect: CGRect, handle: @escaping Handler) {
        let options = self.options
        Task { _ = try? await scan(sampleBuffer, region: regionRect, options: options); await MainActor.run { handle(nil) } }
    }
    public func recognize(image: UIImage, completion: @escaping (DetectResult) -> ()) {
        guard let cg = image.cgImage else { completion(DetectResult()); return }
        let codes = (try? Self.barcodes(cg, options: options)) ?? []
        completion(Self.result(codes))
    }
    func scan(_ sample: CMSampleBuffer, region: CGRect, options: DetecteOptions) async throws -> (ScanObservation, UIImage?, Double, SceneFingerprint) {
        guard let pixel = CMSampleBufferGetImageBuffer(sample) else { throw NSError(domain: "SmartScanner.Frame", code: 1) }
        let full = CIImage(cvPixelBuffer: pixel)
        let fullRect = CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(pixel), height: CVPixelBufferGetHeight(pixel))
        let crop = region == .zero ? fullRect : region.intersection(fullRect).integral
        guard !crop.isEmpty, let cg = context.createCGImage(full, from: CGRect(x: crop.minX, y: fullRect.height-crop.maxY, width: crop.width, height: crop.height)) else { throw NSError(domain: "SmartScanner.Frame", code: 2) }
        var observation = ScanObservation(candidates: []); var elapsed = 0.0
        performanceMetrics = [:]
        let started=ProcessInfo.processInfo.systemUptime*1000
        if options.containsText {
            let run = try await runtime.run(cg)
            let output = run.output
            performanceMetrics = ["modelLoadMs": run.modelLoadMs, "coldStart": run.coldStart ? 1 : 0,
                "detMs": output.detectionTime * 1000, "detPreMs": output.detectionPreprocessTime * 1000,
                "detInferMs": output.detectionInferenceTime * 1000, "detPostMs": output.detectionPostprocessTime * 1000,
                "recMs": output.recognitionTime * 1000, "recPreMs": output.recognitionPreprocessTime * 1000,
                "recInferMs": output.recognitionInferenceTime * 1000, "recPostMs": output.recognitionPostprocessTime * 1000,
                "ocrMs": output.totalTime * 1000]
            elapsed = output.totalTime*1000
            let lines = output.results.map { result -> ScanLine in
                let xs = result.polygon.map { CGFloat($0[0]) }; let ys = result.polygon.map { CGFloat($0[1]) }
                let box = CGRect(x: xs.min() ?? 0, y: ys.min() ?? 0, width: (xs.max() ?? 0)-(xs.min() ?? 0), height: (ys.max() ?? 0)-(ys.min() ?? 0))
                return ScanLine(result.text, confidence: Double(result.confidence), box: box, characterConfidences:result.characterConfidences, characterPositions:result.characterPositions)
            }
            observation = analyze(lines, image:cg)
        }
        if options.contains(.barcode) || options.contains(.qrcode), let fullCG = context.createCGImage(full, from: full.extent) {
            let layoutMetrics=observation.layoutMetrics
            observation=ScanObservation(candidates:observation.candidates + (try Self.barcodes(options == .secretSheet ? cg : fullCG, options:options)),extensionBases:observation.extensionBases,fields:observation.fields,sourceLines:observation.sourceLines,imageBounds:observation.imageBounds,clippedBoxes:observation.clippedBoxes)
            observation.layoutMetrics=layoutMetrics
        }
        elapsed=ProcessInfo.processInfo.systemUptime*1000-started
        return (observation, UIImage(cgImage: cg), elapsed, ScanImageAnalysis.fingerprint(cg))
    }
    func analyze(_ lines:[ScanLine], image:CGImage) -> ScanObservation {
        ScanImageAnalysis.analyze(lines, image:image, lineBreaks:lineBreaks,phoneLineBreaks:phoneLineBreaks,extensionLineBreaks:extensionLineBreaks)
    }
    func refine(_ image:CGImage, observation:ScanObservation, region:CGRect) async throws -> ScanObservation {
        let padding=max(8,region.height*0.35)
        let crop=region.insetBy(dx:-padding,dy:-padding).intersection(observation.imageBounds).integral
        guard !crop.isEmpty,let small=image.cropping(to:crop) else { return observation }
        let w=small.width*2,h=small.height*2
        guard let c=CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else { return observation }
        c.interpolationQuality = .high;c.draw(small,in:CGRect(x:0,y:0,width:w,height:h))
        guard let enlarged=c.makeImage() else { return observation }
        let output=try await runtime.run(enlarged).output
        let replacements=output.results.map { r -> ScanLine in
            let xs=r.polygon.map{CGFloat($0[0])/2+crop.minX},ys=r.polygon.map{CGFloat($0[1])/2+crop.minY}
            return ScanLine(r.text,confidence:Double(r.confidence),box:CGRect(x:xs.min() ?? 0,y:ys.min() ?? 0,width:(xs.max() ?? 0)-(xs.min() ?? 0),height:(ys.max() ?? 0)-(ys.min() ?? 0)))
        }
        guard !replacements.isEmpty else { return observation }
        let retained=observation.sourceLines.filter { !$0.box.intersects(crop) }
        let parsed=NumberParser.extract(retained+replacements,lineBreaks:lineBreaks,imageBounds:observation.imageBounds,clippedBoxes:observation.clippedBoxes,phoneLineBreaks:phoneLineBreaks,extensionLineBreaks:extensionLineBreaks)
        let codes=observation.candidates.filter { $0.kind == .barcode || $0.kind == .qrcode }
        var result=ScanObservation(candidates:parsed.candidates+codes,extensionBases:parsed.extensionBases,fields:parsed.fields,sourceLines:parsed.sourceLines,imageBounds:parsed.imageBounds,clippedBoxes:parsed.clippedBoxes)
        result.layoutMetrics=parsed.layoutMetrics
        return observation.reconcilingLocal(result)
    }
    private static func barcodes(_ cg: CGImage, options: DetecteOptions) throws -> [ScanCandidate] {
        let request = VNDetectBarcodesRequest()
        try VNImageRequestHandler(cgImage: cg).perform([request])
        return (request.results ?? []).compactMap { code in
            guard let value = code.payloadStringValue, !value.isEmpty else { return nil }
            let qr = code.symbology == .qr
            guard options.contains(qr ? .qrcode : .barcode) else { return nil }
            return ScanCandidate(kind: qr ? .qrcode : .barcode, value: value, confidence: 1, direct: false, box: code.boundingBox)
        }
    }
    static func result(_ candidates: [ScanCandidate]) -> DetectResult {
        let result = DetectResult()
        for c in candidates {
            switch c.kind {
            case .phone: result.phone = c.value
            case .privacy: result.privacyNumber = c.value
            case .virtual: result.virtualNumber = c.value
            case .barcode: result.barcode = c.value
            case .qrcode: result.qrcode = c.value
            }
        }
        return result
    }
}

private actor ONNXRuntime {
    private var engine: OCREngine?
    private var running = false
    private var releaseRequested = false
    func run(_ image: CGImage) async throws -> (output: OCRRunResult, modelLoadMs: Double, coldStart: Bool) {
        guard !running else { throw NSError(domain: "SmartScanner.Busy", code: 1) }
        running = true
        defer { running = false; if releaseRequested { engine = nil; releaseRequested = false } }
        let coldStart = engine == nil
        let loadStart = ProcessInfo.processInfo.systemUptime * 1000
        if engine == nil {
            try Self.verifyModels()
            let manager = ORTSessionManager()
            try await manager.loadModels()
            engine = try OCREngine(sessionManager: manager)
        }
        let loadMs = coldStart ? ProcessInfo.processInfo.systemUptime * 1000 - loadStart : 0
        var params = OCRRuntimeParams.noOverrides
        params.textDetLimitSideLen = 640; params.textDetLimitType = "max"
        params.textRecBatchSize = 1; params.textRecScoreThresh = 0.5
        return (try await engine!.run(image, params: params), loadMs, coldStart)
    }
    func release() { if running { releaseRequested = true } else { engine = nil } }
    private static func verifyModels() throws {
        let det = try ModelConfig.detection(); let rec = try ModelConfig.recognition()
        let root = URL(fileURLWithPath: det.modelPath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let manifest = try JSONDecoder().decode([String:String].self, from: Data(contentsOf: root.appendingPathComponent("model-manifest.json")))
        for path in [det.modelPath, det.configPath, rec.modelPath, rec.configPath] {
            let url = URL(fileURLWithPath: path)
            let key = "Models/"+url.deletingLastPathComponent().lastPathComponent+"/"+url.lastPathComponent
            let hash = SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
            guard manifest[key] == hash else { throw NSError(domain: "SmartScanner.ModelIntegrity", code: 1) }
        }
    }
}
