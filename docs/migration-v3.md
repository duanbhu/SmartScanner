# SmartScanner 3.0 · iOS 迁移

最低支持 iOS 15.5。ML Kit 条码与中文 OCR 固定使用 GoogleMLKit 9.0.0，要求 Xcode 16.0 及以上。

ML Kit OCR 使用多帧确认，读取置信度前检查 `confidenceAvailable`。 按场景分别选择 OCR 和条码引擎。

| 场景 | Swift | 业务回调 |
| --- | --- | --- |
| 仅单号 | `orderNumber` | 单号通过校验 |
| 单号＋普通号或隐私号 | `orderAndContact` | 同单单号和任一种号码齐全 |
| 单号＋普通号、隐私号或可选虚拟号 | `orderAndContactWithOptionalVirtual` | 同单单号和任一种启用的号码齐全 |
| 普通号或隐私号 | `contact` | 任一种号码确认 |
| 普通号或虚拟转接号 | `phoneOrVirtual` | 任一种号码确认 |
| 条码或二维码 | `code` | 任一种码成功解码 |

## 混扫与确认

纯单号（`orderNumber`）和手机号或虚拟号（`phoneOrVirtual`）场景默认最小识别间隔为 80 ms，其他场景为 200 ms。显式设置 `recognitionIntervalMs` 可调整间隔，实际识别频率还受设备热状态及处理耗时影响。

条码扫描全屏预览，OCR 只处理指定区域。可按业务设置 `barcodeFormats` 和 `orderNumberPattern`，正则匹配整个单号。纯单号场景 `orderNumber` 默认过滤不足 6 个字符的条码，指定 `orderNumberPattern` 可覆盖该规则。混扫默认不限制单号长度。相同内容的多个码每帧只计一次，保留所有位置。条码与号码分别累计证据，回调前须在同一帧内确认唯一匹配。多个单号都能匹配时等待下一帧。换单清除关联。

直接向 `ScanCore` 提交混扫结果时，两个字段都要提供同一坐标系中的有效位置框。条码在号码框上方时，纵坐标可为负。横向重叠至少达到较窄框的四分之一，纵向间隔最多为较宽框宽度的两倍。相邻且对齐的两张面单仍有误配风险，取景时尽量只保留一张。

条码默认首帧确认。PP-OCR 的清晰候选可按置信度直接确认。使用 `phoneLineBreaks` 与 `extensionLineBreaks` 分别启用手机号和分机换行。隐私号按单行处理。虚拟号结果提供 `virtualMainNumber` 和 `extensionNumber`。静态图片只分析一次，成功时 `confirmationCount` 为 1，`confirmationMethod` 为 `singleImage`。

## 接入

| 需要的能力 | CocoaPods subspec |
| --- | --- |
| 号码解析和确认 | `SmartScanner/Core` |
| 读图或接入自管相机 | `SmartScanner/Session` |
| 内嵌相机 | `SmartScanner/Camera` |
| 弹窗扫码 | `SmartScanner/UI` |
| PP-OCR | `SmartScanner/PPOCR` |
| ML Kit OCR | `SmartScanner/MLKitOCR` |
| Apple Vision 条码 | `SmartScanner/VisionBarcode` |
| ML Kit 条码 | `SmartScanner/MLKitBarcode` |

Objective-C 项目使用同名 `SmartScannerObjc` subspec。首次本地联调可以用下面的路径依赖，发布后按同一 Git 提交固定所选 subspec。

```ruby
pod 'SmartScanner/UI', :path => '/path/to/SmartScanner'
pod 'SmartScanner/PPOCR', :path => '/path/to/SmartScanner'
pod 'SmartScanner/MLKitBarcode', :path => '/path/to/SmartScanner'
```

```swift
let config = ScanConfiguration()
config.scenario = .orderAndContactWithOptionalVirtual
config.allowVirtualNumber = true
config.ocrEngine = .ppocr
config.barcodeEngine = .mlkit
config.mode = .singleShot
config.phoneLineBreaks = true
config.extensionLineBreaks = true

let scanner = ScanItViewController.show(at: self, configuration: config) { result in
    // result.orderNumber 与 result.phoneNo() / result.virtualNumber 属于同一结果。
}
scanner.onError = { error in
    // 显示缺失模块、配置或推理错误。
}
```

内嵌页面由 `CameraScanViewable.makeDetector()` 返回 `ImageDetector(configuration: config)`。用 `configRecognize` 绑定结果，然后启动扫描。切换场景时调用 `setConfiguration`，切换前先暂停并更新号码框。自管相机可通过 `recognize(sampleBuffer:regionRect:previewRegion:)` 传入号码框和可见预览在视频帧中的像素坐标。静态图片使用 `try await ImageDetector.recognize(image:configuration:)`。没有完整结果时返回 `nil`，SDK 扫码页会提示重试。

Objective-C 使用 `SmartScannerObjcScanSession(preview:configuration:)`，弹窗使用 `presentFrom:configuration:needAutoImage:completion:`。

| 旧入口 | 新入口 |
| --- | --- |
| `ImageDetector(options:engine:)`、`ImageDetector(options:engines:)` | `ImageDetector(configuration:)` |
| `reset(detecteOptions:)` | `setConfiguration(_:)` |
| `ScanItViewController.show(at:itType:callback:)` | `show(at:configuration:onResult:)`，读取结构化结果 |
| `ONNXEngine`、`PaddleEngine`、`AppleEngine`、`GoogleEngine` | 选择配置中的 OCR 或条码引擎 |
| `/ONNX`、`/Paddle`、`/Google` | 按上表选择独立 subspec |

## 验收与性能

按同设备、同引擎、同样本记录旧版与新版。按单号、普通号、隐私号、虚拟号、条码或二维码以及混扫统计正确率、漏读率、错配数和 P50/P95。超时样本计入漏读，整单耗时从目标进入取景区域到完整业务回调。至少覆盖同号换单、换行缺字、多码同框、低置信度、分隔符漏读、暂停重入和照片失败。

`parallelRecognition` 可用于对照串行与受限并行。两路同帧结果合并后才进入确认，设备热状态升高时使用串行。局部重试和相机帧的寿命仍受原会话上限限制。分别记录排队、转换、识别、确认、照片及回调耗时。建议先用 30 分钟连续运行比较开始与结束阶段的耗时和内存趋势，清晰单行号码 P95 增幅目标为 10% 以内。
