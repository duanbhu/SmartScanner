# SmartScanner 3.0 · iOS

支持 iOS 15.1 及以上。通过 CocoaPods 为 Swift 或 Objective-C 应用选择号码识别和条码引擎。号码支持 PP-OCRv6 Tiny（ONNX Runtime）和 ML Kit，条码支持 Apple Vision 和 ML Kit。

本分支独立维护 iOS。[Android SDK](https://github.com/duanbhu/SmartScanner-Android) 已迁至独立仓库。两个平台独立提交、测试及发布，版本标签分别管理。

## 接入

见 [3.0 接入与迁移说明](docs/migration-v3.md)。联调时可使用本地路径或固定本分支的提交。Podspec 中的版本号不表示同名标签已经发布。

## 运行示例

```sh
swift test
cd Example
pod install
open SmartScanner.xcworkspace
```

示例默认使用 PP-OCRv6 和 ML Kit 条码。运行 `SMARTSCANNER_GOOGLE=1 pod install` 可额外引入 ML Kit OCR。运行 `SMARTSCANNER_CODE_ONLY=1 pod install` 可构建纯扫码版本。

混扫使用全屏预览读码、红线附近识别号码。示例在缓存目录轮换保存两份 `pair-detail-*.jsonl`，合计最多 300 条，包含明文号码和条码。SDK 默认关闭此诊断回调。
