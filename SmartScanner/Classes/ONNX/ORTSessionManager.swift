import Foundation
import onnxruntime_objc

actor ORTSessionManager {
    private static let environment = try? ORTEnv(loggingLevel: .warning)
    private var detSession: ORTSession?
    private var recSession: ORTSession?
    func loadModels() throws {
        guard let env = Self.environment else { throw NSError(domain: "SmartScanner.ORT", code: 1) }
        let options = try ORTSessionOptions()
        try options.setGraphOptimizationLevel(.all)
        try options.setIntraOpNumThreads(2)
        detSession = try ORTSession(env: env, modelPath: ModelConfig.detection().modelPath, sessionOptions: options)
        recSession = try ORTSession(env: env, modelPath: ModelConfig.recognition().modelPath, sessionOptions: options)
    }
    func runDetection(inputData: [Float], shape: [Int]) throws -> [String: (data: [Float], shape: [Int])] {
        guard let session = detSession else { throw NSError(domain: "SmartScanner.ORT", code: 2) }
        return try run(session, inputData, shape)
    }
    func runRecognition(inputData: [Float], shape: [Int]) throws -> [String: (data: [Float], shape: [Int])] {
        guard let session = recSession else { throw NSError(domain: "SmartScanner.ORT", code: 2) }
        return try run(session, inputData, shape)
    }
    private func run(_ session: ORTSession, _ input: [Float], _ shape: [Int]) throws -> [String: (data: [Float], shape: [Int])] {
        let bytes = NSMutableData(bytes: input, length: input.count * MemoryLayout<Float>.size)
        let tensor = try ORTValue(tensorData: bytes, elementType: .float, shape: shape.map { NSNumber(value: $0) })
        guard let name = try session.inputNames().first else { throw NSError(domain: "SmartScanner.ORT", code: 3) }
        let output = try session.run(withInputs: [name: tensor], outputNames: Set(session.outputNames()), runOptions: nil)
        var result: [String: (data: [Float], shape: [Int])] = [:]
        for (name, value) in output {
            let data = try value.tensorData() as Data
            result[name] = (data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }, try value.tensorTypeAndShapeInfo().shape.map { $0.intValue })
        }
        return result
    }
}
