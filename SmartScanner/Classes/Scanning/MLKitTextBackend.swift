import UIKit
import MLKitVision
import MLKitTextRecognitionCommon
import MLKitTextRecognitionChinese

final class MLKitTextBackend: TextBackend {
    private static let queue = DispatchQueue(label: "com.smartscanner.mlkit.text")
    private var recognizer: TextRecognizer?
    let providesConfidence = false
    let supportsLocalRefinement = false
    let metrics: [String: Double] = [:]

    func recognize(_ image: CGImage) async throws -> [ScanLine] {
        try await withCheckedThrowingContinuation { continuation in
            Self.queue.async { [self] in
                continuation.resume(with: Result {
                    if recognizer == nil { recognizer = TextRecognizer.textRecognizer(options: ChineseTextRecognizerOptions()) }
                    return try recognizer!.results(in: VisionImage(image: UIImage(cgImage: image))).blocks
                        .flatMap(\.lines).map { ScanLine($0.text, confidence: 0, box: $0.frame) }
                })
            }
        }
    }

    func release() { Self.queue.async { [self] in recognizer = nil } }
}
