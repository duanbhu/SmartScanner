import Foundation

/// 旧入口继续使用真正的 ML Kit；会话级换行配置以 ScanConfiguration 为准。
@objc(SmartScannerGoogleEngineUpgrade)
public class GoogleEngineUpgrade: GoogleEngine {
    public func setNewlineHandling(enabled: Bool) { lineBreaks = enabled }
}
