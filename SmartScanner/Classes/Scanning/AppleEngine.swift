import Foundation

/// Legacy API name; text recognition always uses PP-OCRv6 ONNX.
@objc(SmartScannerAppleEngine)
public class AppleEngine: ONNXEngine {
    public func setNewlineHandling(enabled: Bool) { lineBreaks = enabled }
}
