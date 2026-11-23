import UIKit
import CoreMedia

/// 单次扫描兼容入口，沿用调用方指定的内建后端。
@objc(SmartScannerImageDetectorUpgrade)
public class ImageDetectorUpgrade: ImageDetector {
    public override init(options: DetecteOptions, engines: DetecteEngineProtocol...) {
        // 保留单次模式，多后端或自定义实现仍明确拒绝。
        super.init(options: options, engines: engines.first(where: { !($0 is RealtimeRecognitionEngine) }) ?? engines.first ?? ONNXEngine(options: options))
        let c = ScanConfiguration(); c.mode = .singleShot; setConfiguration(c)
        if engines.count > 1 || engines.contains(where: { !($0 is RealtimeRecognitionEngine) }) { rejectEngineSelection() }
    }
}
