import UIKit
import CoreMedia

#if canImport(MLKitTextRecognitionChinese) && canImport(MLKitBarcodeScanning)
import MLKitVision
import MLKitTextRecognition
import MLKitTextRecognitionChinese
import MLKitBarcodeScanning
#endif

/// 真正的 ML Kit 后端；需集成 SmartScanner/Google，不会自动切换为 ONNX。
@objc(SmartScannerGoogleEngine)
public class GoogleEngine: NSObject, DetecteEngineProtocol, RealtimeRecognitionEngine {
    var lineBreaks = false
    var phoneLineBreaks: Bool?
    var extensionLineBreaks: Bool?
    var providesTextConfidence: Bool { false }
    private var options: DetecteOptions

    #if canImport(MLKitTextRecognitionChinese) && canImport(MLKitBarcodeScanning)
    // ML Kit 工厂可能返回共享实例。跨页面也必须串行，防止底层 Pipeline 并发崩溃。
    private static let recognitionQueue = DispatchQueue(label:"com.smartscanner.mlkit.recognition")
    private var textRecognizer: TextRecognizer?
    private var barcodeScanner: BarcodeScanner?
    private let context = CIContext(options:[.cacheIntermediates:false])
    var availabilityError: NSError? { nil }
    #else
    var availabilityError: NSError? {
        NSError(domain:"SmartScanner.EngineUnavailable", code:1,
                userInfo:[NSLocalizedDescriptionKey:"GoogleEngine requires the SmartScanner/Google or SmartScannerObjc/Google subspec"])
    }
    #endif

    public init(options: DetecteOptions) { self.options = options; super.init() }
    public func response(_ response: inout RecognitionResponse) {}
    public func reset(detecteOptions: DetecteOptions) { options = detecteOptions }
    public func releaseResources() {
        #if canImport(MLKitTextRecognitionChinese) && canImport(MLKitBarcodeScanning)
        Self.recognitionQueue.async { [self] in textRecognizer = nil; barcodeScanner = nil }
        #endif
    }
    public func recognize(sampleBuffer: CMSampleBuffer, regionRect: CGRect, handle: @escaping Handler) {
        let options = self.options
        Task {
            let output = try? await scan(sampleBuffer, region:regionRect, options:options)
            await MainActor.run { handle(output?.1) }
        }
    }
    /// 可从主线程调用；同步 ML Kit 识别仅在全局后台队列执行，结果异步回到主线程。
    public func recognize(image: UIImage, completion: @escaping (DetectResult) -> ()) {
        #if canImport(MLKitTextRecognitionChinese) && canImport(MLKitBarcodeScanning)
        let options = self.options
        // sync 可能借用调用线程，不能用它绕过 ML Kit 禁止主线程 results(in:) 的约束。
        Self.recognitionQueue.async { [self] in
            let result = autoreleasepool {
                ONNXEngine.result((try? codes(image, options:options)) ?? [])
            }
            DispatchQueue.main.async { completion(result) }
        }
        #else
        DispatchQueue.main.async { completion(DetectResult()) }
        #endif
    }

    func scan(_ sample: CMSampleBuffer, region: CGRect, options: DetecteOptions) async throws -> (ScanObservation, UIImage?, Double, SceneFingerprint) {
        #if canImport(MLKitTextRecognitionChinese) && canImport(MLKitBarcodeScanning)
        let lineBreaks = self.lineBreaks
        let phoneLineBreaks=self.phoneLineBreaks, extensionLineBreaks=self.extensionLineBreaks
        // 协调器已在后台 Task 执行；同步进入全局队列，保持帧和 ML Kit 实例的串行所有权。
        return try Self.recognitionQueue.sync {
            try autoreleasepool {
                let started = ProcessInfo.processInfo.systemUptime * 1000
                guard let pixel = CMSampleBufferGetImageBuffer(sample) else { throw NSError(domain:"SmartScanner.Frame",code:1) }
                let full = CIImage(cvPixelBuffer:pixel)
                let bounds = CGRect(x:0,y:0,width:CVPixelBufferGetWidth(pixel),height:CVPixelBufferGetHeight(pixel))
                let crop = region == .zero ? bounds : region.intersection(bounds).integral
                guard !crop.isEmpty,
                      let cg = context.createCGImage(full,from:CGRect(x:crop.minX,y:bounds.height-crop.maxY,width:crop.width,height:crop.height)) else {
                    throw NSError(domain:"SmartScanner.Frame",code:2)
                }
                let image = UIImage(cgImage:cg)
                var observation = ScanObservation(candidates:[])
                if options.containsText {
                    if textRecognizer == nil { textRecognizer = TextRecognizer.textRecognizer(options:ChineseTextRecognizerOptions()) }
                    let text = try textRecognizer!.results(in:VisionImage(image:image))
                    let lines = text.blocks.flatMap(\.lines).map { ScanLine($0.text,confidence:0,box:$0.frame) }
                    observation = ScanImageAnalysis.analyze(lines,image:cg,lineBreaks:lineBreaks,phoneLineBreaks:phoneLineBreaks,extensionLineBreaks:extensionLineBreaks)
                }
                let codeImage: UIImage
                if options != .secretSheet, options.contains(.barcode) || options.contains(.qrcode),
                   let fullCG = context.createCGImage(full,from:full.extent) { codeImage = UIImage(cgImage:fullCG) }
                else { codeImage = image }
                let found = try codes(codeImage,options:options)
                let layoutMetrics=observation.layoutMetrics
                observation = ScanObservation(candidates:observation.candidates+found,extensionBases:observation.extensionBases,
                    fields:observation.fields,sourceLines:observation.sourceLines,imageBounds:observation.imageBounds,clippedBoxes:observation.clippedBoxes)
                observation.layoutMetrics=layoutMetrics
                return (observation,image,ProcessInfo.processInfo.systemUptime*1000-started,ScanImageAnalysis.fingerprint(cg))
            }
        }
        #else
        throw availabilityError!
        #endif
    }

    #if canImport(MLKitTextRecognitionChinese) && canImport(MLKitBarcodeScanning)
    private func codes(_ image: UIImage, options: DetecteOptions) throws -> [ScanCandidate] {
        guard options.contains(.barcode) || options.contains(.qrcode) else { return [] }
        if barcodeScanner == nil { barcodeScanner = BarcodeScanner.barcodeScanner(options:BarcodeScannerOptions(formats:.all)) }
        return try barcodeScanner!.results(in:VisionImage(image:image)).compactMap { code in
            guard let value = code.rawValue, !value.isEmpty else { return nil }
            let isQR = [BarcodeFormat.dataMatrix,.qrCode,.PDF417,.aztec].contains(code.format)
            guard options.contains(isQR ? .qrcode : .barcode) else { return nil }
            return ScanCandidate(kind:isQR ? .qrcode : .barcode,value:value,confidence:1,direct:false,box:code.frame)
        }
    }
    #endif
}
