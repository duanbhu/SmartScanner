import UIKit
import CryptoKit

final class PPOCRTextBackend: TextBackend {
    let providesConfidence = true
    let supportsLocalRefinement = true
    private let runtime = ONNXRuntime()
    private(set) var metrics: [String: Double] = [:]

    func recognize(_ image: CGImage) async throws -> [ScanLine] {
        let run = try await runtime.run(image)
        let output = run.output
        metrics = ["modelLoadMs": run.modelLoadMs, "coldStart": run.coldStart ? 1 : 0,
            "detMs": output.detectionTime*1000, "detPreMs": output.detectionPreprocessTime*1000,
            "detInferMs": output.detectionInferenceTime*1000, "detPostMs": output.detectionPostprocessTime*1000,
            "recMs": output.recognitionTime*1000, "recPreMs": output.recognitionPreprocessTime*1000,
            "recInferMs": output.recognitionInferenceTime*1000, "recPostMs": output.recognitionPostprocessTime*1000,
            "ocrMs": output.totalTime*1000]
        return output.results.map { result in
            let xs = result.polygon.map { CGFloat($0[0]) }
            let ys = result.polygon.map { CGFloat($0[1]) }
            let x = xs.min() ?? 0, y = ys.min() ?? 0
            return ScanLine(result.text, confidence: Double(result.confidence),
                box: CGRect(x: x, y: y, width: (xs.max() ?? x)-x, height: (ys.max() ?? y)-y),
                characterConfidences: result.characterConfidences, characterPositions: result.characterPositions)
        }
    }

    func release() { Task { await runtime.release() } }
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
