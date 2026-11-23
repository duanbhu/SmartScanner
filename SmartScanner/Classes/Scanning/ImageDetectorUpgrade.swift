import UIKit
import CoreMedia

/// Legacy single-shot entry point backed by the same ONNX coordinator.
@objc(SmartScannerImageDetectorUpgrade)
public class ImageDetectorUpgrade: ImageDetector {
    public override init(options: DetecteOptions, engines: DetecteEngineProtocol...) {
        // Only built-in aliases are accepted by the base coordinator.
        super.init(options: options, engines: engines.first(where: { !($0 is ONNXEngine) }) ?? engines.first ?? ONNXEngine(options: options))
        let c = ScanConfiguration(); c.mode = .singleShot; setConfiguration(c)
        if engines.contains(where: { !($0 is ONNXEngine) }) { stop() }
    }
}
