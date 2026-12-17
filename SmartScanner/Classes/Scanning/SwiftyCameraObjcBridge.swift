import UIKit

@objc(SmartScannerObjcBridge)
public final class SmartScannerObjcBridge: NSObject {
    @objc(presentFrom:configuration:needAutoImage:completion:)
    public static func present(from presenter: UIViewController?, configuration: ScanConfiguration,
                               needAutoImage: Bool, completion: @escaping (DetectResult) -> Void) {
        ScanItViewController.show(at: presenter, configuration: configuration,
                                  isNeedAutoImage: needAutoImage, onResult: completion)
    }
}
