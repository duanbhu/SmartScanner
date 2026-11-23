import Foundation

/// Legacy API name; text recognition always uses PP-OCRv6 ONNX.
@objc(SmartScannerGoogleEngineUpgrade)
public class GoogleEngineUpgrade: ONNXEngine {
    public func setNewlineHandling(enabled: Bool) { lineBreaks = enabled }
}
