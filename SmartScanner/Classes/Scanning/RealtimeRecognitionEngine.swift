import UIKit
import CoreMedia

@objc(SmartScannerOcrEngine)
public enum OcrEngine: Int { case disabled, ppocr, mlkit }

@objc(SmartScannerBarcodeEngine)
public enum BarcodeEngine: Int { case disabled, vision, mlkit }

protocol TextBackend: AnyObject {
    var providesConfidence: Bool { get }
    var supportsLocalRefinement: Bool { get }
    var metrics: [String: Double] { get }
    func recognize(_ image: CGImage) async throws -> [ScanLine]
    func release()
}

protocol CodeBackend: AnyObject {
    func decode(_ image: CGImage, options: DetecteOptions) throws -> [ScanCandidate]
}

final class FrameRecognizer {
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let text: TextBackend?
    private let codes: CodeBackend?
    let availabilityError: NSError?
    var performanceMetrics: [String: Double] = [:]
    var providesTextConfidence: Bool { text?.providesConfidence ?? true }
    var supportsLocalRefinement: Bool { text?.supportsLocalRefinement ?? false }

    init(ocr: OcrEngine, barcode: BarcodeEngine) {
        switch ocr {
        case .disabled: text = nil
        case .ppocr:
            #if SMARTSCANNER_PPOCR
            text = PPOCRTextBackend()
            #else
            text = nil
            #endif
        case .mlkit:
            #if SMARTSCANNER_MLKIT_TEXT
            text = MLKitTextBackend()
            #else
            text = nil
            #endif
        }
        switch barcode {
        case .disabled: codes = nil
        case .vision:
            #if SMARTSCANNER_VISION
            codes = VisionCodeBackend()
            #else
            codes = nil
            #endif
        case .mlkit:
            #if SMARTSCANNER_MLKIT_CODE
            codes = MLKitCodeBackend()
            #else
            codes = nil
            #endif
        }
        let missing = text == nil && ocr != .disabled ? (ocr == .ppocr ? "PPOCR" : "MLKitOCR") :
            (codes == nil && barcode != .disabled ? (barcode == .vision ? "VisionBarcode" : "MLKitBarcode") : nil)
        availabilityError = missing.map { NSError(domain: "SmartScanner.EngineUnavailable", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Include the \($0) subspec for the selected engine"]) }
    }

    init(text: TextBackend?, codes: CodeBackend?) {
        self.text = text
        self.codes = codes
        availabilityError = nil
    }

    func scan(_ sample: CMSampleBuffer, region: CGRect, previewRegion: CGRect, options: DetecteOptions, settings: ScanSettings) async throws -> (ScanObservation, UIImage?, Double, SceneFingerprint) {
        if let availabilityError { throw availabilityError }
        guard let pixel = CMSampleBufferGetImageBuffer(sample) else { throw NSError(domain: "SmartScanner.Frame", code: 1) }
        let started = Self.now
        let input = CIImage(cvPixelBuffer: pixel)
        let bounds = input.extent
        let preview = previewRegion == .zero ? bounds : previewRegion.intersection(bounds).integral
        let textRegion = text == nil || region == .zero ? preview : region.intersection(bounds).integral

        func render(_ rect: CGRect) throws -> CGImage {
            let crop = CGRect(x: rect.minX, y: bounds.height - rect.maxY, width: rect.width, height: rect.height)
            guard !rect.isEmpty, let image = context.createCGImage(input, from: crop) else {
                throw NSError(domain: "SmartScanner.Frame", code: 2)
            }
            return image
        }

        let image = try render(textRegion)
        let codeImage = codes != nil && preview != textRegion ? try render(preview) : image
        let fingerprint = ScanImageAnalysis.fingerprint(image)
        let conversion = Self.now-started
        // Keep all boxes relative to the analysis image, including codes outside the text crop.
        let codeOffset = CGPoint(x: preview.minX - textRegion.minX, y: preview.minY - textRegion.minY)
        let observation = try await recognize(image, codeImage: codeImage, codeOffset: codeOffset, options: options, settings: settings)
        performanceMetrics["frameConversionMs"] = conversion
        return (observation, UIImage(cgImage: image), Self.now-started, fingerprint)
    }

    func recognize(_ image: CGImage, options: DetecteOptions, settings: ScanSettings) async throws -> ScanObservation {
        try await recognize(image, codeImage: image, codeOffset: .zero, options: options, settings: settings)
    }

    private func recognize(_ image: CGImage, codeImage: CGImage, codeOffset: CGPoint, options: DetecteOptions, settings: ScanSettings) async throws -> ScanObservation {
        if let availabilityError { throw availabilityError }
        let code: ([ScanCandidate], Double)
        let ocr: ([ScanLine], Double)
        if settings.parallelRecognition && codes != nil && text != nil && ProcessInfo.processInfo.thermalState.rawValue <= ProcessInfo.ThermalState.fair.rawValue {
            async let decoded = decode(codeImage, options: options)
            async let recognized = recognizeText(image, settings: settings)
            (code, ocr) = try await (decoded, recognized)
        } else {
            code = try decode(codeImage, options: options)
            ocr = try await recognizeText(image, settings: settings)
        }
        let (found, decodeMs) = code
        let (lines, textMs) = ocr
        var observation = analyze(lines, image: image, settings: settings)
        let positionedCodes = codeOffset == .zero ? found : found.map { candidate in
            ScanCandidate(kind: candidate.kind, value: candidate.value, confidence: candidate.confidence,
                          direct: candidate.direct, box: candidate.box.isEmpty ? .zero : candidate.box.offsetBy(dx: codeOffset.x, dy: codeOffset.y),
                          barcodeFormat: candidate.barcodeFormat)
        }
        observation = merging(observation, codes: positionedCodes)
        performanceMetrics = (text?.metrics ?? [:]).merging(["barcodeTotalMs": decodeMs, "barcodeCandidates": Double(found.count), "textTotalMs": textMs]) { _, new in new }
        return observation
    }

    private func decode(_ image: CGImage, options: DetecteOptions) throws -> ([ScanCandidate], Double) {
        guard let codes else { return ([], 0) }
        let started = Self.now
        let result = try codes.decode(image, options: options)
        return (result, Self.now-started)
    }

    private func recognizeText(_ image: CGImage, settings: ScanSettings) async throws -> ([ScanLine], Double) {
        guard let text else { return ([], 0) }
        let started = Self.now
        #if SMARTSCANNER_PPOCR
        if let backend = text as? PPOCRTextBackend {
            let result = try await backend.recognize(image, settings: settings)
            return (result, Self.now-started)
        }
        #endif
        let result = try await text.recognize(image)
        return (result, Self.now-started)
    }

    func refine(_ image: CGImage, observation: ScanObservation, region: CGRect, settings: ScanSettings) async throws -> ScanObservation {
        guard let text else { return observation }
        let padding = max(8, region.height*0.35)
        let crop = region.insetBy(dx: -padding, dy: -padding).intersection(observation.imageBounds).integral
        guard !crop.isEmpty, let small = image.cropping(to: crop),
              let context = CGContext(data: nil, width: small.width*2, height: small.height*2, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return observation }
        context.interpolationQuality = .high
        context.draw(small, in: CGRect(x: 0, y: 0, width: context.width, height: context.height))
        guard let enlarged = context.makeImage() else { return observation }
        let replacements = try await text.recognize(enlarged).map { line in
            let b = line.box
            return ScanLine(line.text, confidence: line.confidence,
                box: CGRect(x: b.minX/2+crop.minX, y: b.minY/2+crop.minY, width: b.width/2, height: b.height/2),
                characterConfidences: line.characterConfidences, characterPositions: line.characterPositions)
        }
        guard !replacements.isEmpty else { return observation }
        let parsed = analyze(observation.sourceLines.filter { !$0.box.intersects(crop) } + replacements, image: image, settings: settings)
        return observation.reconcilingLocal(merging(parsed, codes: observation.candidates.filter { $0.kind.isCode }))
    }

    func releaseResources() { text?.release() }
    private static var now: Double { ProcessInfo.processInfo.systemUptime*1000 }

    private func analyze(_ lines: [ScanLine], image: CGImage, settings: ScanSettings) -> ScanObservation {
        ScanImageAnalysis.analyze(lines, image: image, lineBreaks: settings.lineBreaks,
            phoneLineBreaks: settings.phoneLineBreaks, extensionLineBreaks: settings.extensionLineBreaks)
    }

    private func merging(_ observation: ScanObservation, codes: [ScanCandidate]) -> ScanObservation {
        var result = ScanObservation(candidates: observation.candidates+codes, extensionBases: observation.extensionBases,
            fields: observation.fields, sourceLines: observation.sourceLines, imageBounds: observation.imageBounds,
            clippedBoxes: observation.clippedBoxes)
        result.layoutMetrics = observation.layoutMetrics
        return result
    }
}
