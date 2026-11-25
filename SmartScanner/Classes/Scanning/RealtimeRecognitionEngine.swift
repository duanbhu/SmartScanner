import UIKit
import CoreMedia

@objc(SmartScannerRecognitionEngine)
public enum ScannerEngine: Int {
    case onnx, google
}

/// 仅接纳 SDK 内建后端；调用方通过公开的 engine 参数选择，不隐式回退。
protocol RealtimeRecognitionEngine: AnyObject, DetecteEngineProtocol {
    var lineBreaks: Bool { get set }
    var phoneLineBreaks: Bool? { get set }
    var extensionLineBreaks: Bool? { get set }
    var performanceMetrics: [String: Double] { get }
    var availabilityError: NSError? { get }
    var providesTextConfidence: Bool { get }
    var supportsLocalRefinement: Bool { get }
    func scan(_ sample: CMSampleBuffer, region: CGRect, options: DetecteOptions) async throws -> (ScanObservation, UIImage?, Double, SceneFingerprint)
    func refine(_ image: CGImage, observation: ScanObservation, region: CGRect) async throws -> ScanObservation
}

extension RealtimeRecognitionEngine {
    var performanceMetrics: [String: Double] { [:] }
    var availabilityError: NSError? { nil }
    var providesTextConfidence: Bool { true }
    var supportsLocalRefinement: Bool { false }
    func refine(_ image: CGImage, observation: ScanObservation, region: CGRect) async throws -> ScanObservation { observation }

    func settings(configuration: ScanConfiguration, options: DetecteOptions) throws -> ScanSettings {
        var settings = configuration.snapshot(options)
        try settings.validate()
        if !providesTextConfidence {
            // ML Kit iOS 没有行置信度。0 表示未知，只使用不同帧确认，不能高分直出。
            settings.minimumConfidence = 0
            settings.highConfidence = 1
        }
        return settings
    }
}

extension ONNXEngine: RealtimeRecognitionEngine {
    var supportsLocalRefinement: Bool { true }
}
