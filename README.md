# SmartScanner 2.0

iOS / Android 全屏视频流号码扫描，默认使用 PP-OCRv6 Tiny ONNX + ONNX Runtime；两端可由调用方选择真正的 Google ML Kit。支持手机号、隐私号、手机号加 3～4 位分机的虚拟号，以及独立的本地条码／二维码识别。

部署基线为 iOS 15.1+、Android API 26+。当前代码尚未发布到 CocoaPods / Maven，iOS 可使用 Git 分支或本地集成，Android 使用构建出的本地 Maven 仓库。

## iOS

```ruby
pod 'SmartScanner/ONNX', :path => '/path/to/SmartScanner'
# Objective-C 工程二选一：
# pod 'SmartScannerObjc/ONNX', :path => '/path/to/SmartScanner'
```

Swift / Objective-C 旧入口和 options rawValue 保留。`Apple`、`Paddle` 及旧引擎类名为 ONNX 兼容别名；`GoogleEngine` / `GoogleEngineUpgrade` 则使用真正的 Google ML Kit。`Core` 包含 ONNX 模型与依赖。移除宿主自己声明的 DHPaddleLiteSDK、PaddleLiteiOS。

需要 Google 时额外接入 `SmartScanner/Google`（ObjC 对应 `SmartScannerObjc/Google`），该可选 subspec 固定 GoogleMLKit 6.0.0，与现有 MobileExt 基线一致；仅 `/ONNX` 不引入 ML Kit。调用方在创建 detector 时选一个后端：

```ruby
pod 'SmartScanner/ONNX', :git => 'https://github.com/duanbhu/SmartScanner.git', :branch => 'codex/onnx-realtime-scanner'
pod 'SmartScanner/Google', :git => 'https://github.com/duanbhu/SmartScanner.git', :branch => 'codex/onnx-realtime-scanner'
```

```swift
// 可由调用方的配置决定，两个页面可以选择不同后端。
let detector = ImageDetector(options: .virtualPhone, engine: .onnx)
let privacyDetector = ImageDetector(options: .secretSheet, engine: .google)
// 旧写法同样有效：ImageDetector(options: .secretSheet, engines: GoogleEngine(options: .secretSheet))
```

Google 未集成时选择它，`lastError` 返回 `SmartScanner.EngineUnavailable`；不自动回退。一次传入多个 engines 会报 `SmartScanner.UnsupportedEngine`，避免静默忽略调用方的选择。运行中切换应停止并替换 detector，旧票和待回调结果不迁移。`ScanItViewController` 在加载前设置 `recognitionEngine`；ObjC 会话可使用新增的 `initWithPreview:detectOptions:engine:`，枚举为 `SmartScannerRecognitionEngine`。

ML Kit iOS 文本没有行置信度，Google 文本统一走配置的多帧确认；`DetectResult.confidenceAvailable` 为 false，文本置信度为 0 表示未知，置信度阈值仅应用于提供分数的 ONNX 文本。两种后端共用字段风险、换行、取消和连续去重；Google 的文字及条码识别均全局串行。`.secretSheet` 在两种后端都要求条码和号码在同一 ROI 内共同出现，不能直接沿用只覆盖号码的窄框。

Google 的公开图片入口 `recognize(image:completion:)` 可直接从主线程调用，识别异步进入全局串行后台队列，completion 异步回到主线程；调用方式不变，不依赖调用方自行切换后台。`DetecteEngineProtocol` 的图片 completion 标注为 `@escaping`，支持方法返回后交付结果。

可选 Google 构建验证：`cd Example && SMARTSCANNER_GOOGLE=1 pod install`；默认 `pod install` 保持仅 ONNX。

```swift
let options: DetecteOptions = [.phoneNumber, .virtualNumber]
let detector = ImageDetector(options: options, engines: ONNXEngine(options: options))
let config = ScanConfiguration()
config.minimumConfirmations = 3
config.mode = .continuous
config.supportsLineBreaks = true // 需要识别折行号码时启用
// 需要按类型覆盖时设置 phoneConfirmations / privacyConfirmations / virtualConfirmations。
detector.setConfiguration(config)
detector.completion { result in
    // 主线程。手机号不会因为停留在框内而按固定时间重复返回。
    consume(result)
}
cameraCapturer.outputSampleBuffer { buffer, region in
    detector.recognize(sampleBuffer: buffer, regionRect: region)
}
cameraCapturer.onRegionChange = { [weak detector] in detector?.rescanCurrentTarget() }
detector.start()
cameraCapturer.start()
```

离开页面调用 `detector.pause()`、`cameraCapturer.stop()`；恢复时调用 `resume()` / `start()`。明确结束会话用 `stop()`，释放模型用 `releaseResources()`。`rescanCurrentTarget()` 明确允许再次返回当前号码。后台恢复保留已实际交付的抑制标记。

```objc
#import <SmartScannerObjc/SmartScannerObjc.h>

self.scanSession = [[SmartScannerObjcScanSession alloc]
    initWithPreview:self.previewView
    detectOptions:[SmartScannerObjcDetectOptions virtualPhone]];
SmartScannerScanConfiguration *config = [SmartScannerScanConfiguration new];
config.minimumConfirmations = @3;
config.mode = SmartScannerScanModeContinuous;
config.supportsLineBreaks = YES;
[self.scanSession setConfiguration:config];
[self.scanSession setResultHandler:^(SmartScannerDetectResult *result) {
    // 处理 result.phone / virtualNumber / privacyNumber。
}];
[self.scanSession setRegionRectInPreview:self.scanRect];
[self.scanSession start];
```

`ImageDetector`、`SmartScannerObjcScanSession` 默认连续；`ImageDetectorUpgrade`、`ScanItViewController` 和旧 ObjC 静态弹出页默认单次。页面的 `scanConfiguration` 可改为 continuous；ObjC 新增带 configuration 的 present 重载，旧 selector 保持。

Info.plist 必须包含 `NSCameraUsageDescription`。现有 OpenCV 4.3.0 依赖的模拟器切片为 x86_64，Apple Silicon 模拟器测试使用 Rosetta destination，并排除模拟器 arm64；真机为 arm64。具体命令见 [构建与验收](docs/implementation-validation.md)。

## Android

```bash
cd android
JAVA_HOME=/path/to/jdk17 bash ./gradlew :sample-kotlin:assembleDebug :sample-java:assembleDebug publishAllPublicationsToDistributionRepository
```

`android/build/repository` 是带 POM / Gradle metadata 的本地 Maven 仓库。将该目录配置为 Maven repository，然后使用：

```kotlin
implementation("com.smartscanner:scanner-sdk:2.0.0")
// 条码／二维码实现按需接入；仅识别号码时都可以不加。
implementation("com.smartscanner:scanner-barcode:2.0.0") // zxing-cpp
// implementation("com.smartscanner:scanner-barcode-mlkit:2.0.0") // ML Kit 条码
// implementation("com.smartscanner:scanner-google:2.0.0") // ML Kit 中文 OCR
```

`scanner-sdk` 不强制依赖条码实现。原先使用条码／二维码的宿主需显式加入 `scanner-barcode`（ZXing）或 `scanner-barcode-mlkit`（ML Kit），也可以同时加入并由调用方选择。`scanner-google` 仅包含文字后端，不会带入 ML Kit 条码；`scanner-barcode-mlkit` 不带入 OCR 或 ZXing。仅识别号码时不会加载条码后端。

不能仅复制 scanner-sdk 的聚合 AAR；必须保留传递依赖。正式示例 Release 只打包 arm64-v8a；Debug 支持 arm64-v8a / x86_64。宿主也应设置自己的 ABI 过滤；本次未验收 32 位设备。

```kotlin
val model = ViewModelProvider(this)[ScannerViewModel::class.java]
val config = ScanConfiguration().apply {
    kinds = setOf(ScanKind.phone, ScanKind.virtual)
    minimumConfirmations = 3
    supportsLineBreaks = true
}
if (!model.session.isConfigured) model.session.configure(config, ScannerEngine.ONNX, BarcodeEngine.ZXING)
model.session.resultListener = ScanResultListener { result -> consume(result) }
scannerView.bind(this, model.session) // 先请求并获得 CAMERA 权限
```

```java
ScannerViewModel model = new ViewModelProvider(this).get(ScannerViewModel.class);
ScanConfiguration config = new ScanConfiguration();
config.setMinimumConfirmations(3);
config.setSupportsLineBreaks(true);
model.getSession().configure(config, ScannerEngine.ONNX, BarcodeEngine.ZXING);
model.getSession().setResultListener(result -> consume(result));
scannerView.bind(this, model.getSession());
```

文字后端用 `ScannerEngine.ONNX` / `GOOGLE`，条码后端用 `BarcodeEngine.ZXING` / `MLKIT`，两项独立，例如 `session.configure(config, ScannerEngine.ONNX, BarcodeEngine.MLKIT)`。原有 `configure(config)` 入口保留，首次默认 ONNX + ZXing，后续保留主线程实际应用该次配置时的选择；后台连续配置不会读取旧默认值。`ScanSession(context, engine, codeEngine)` 和 `ScanContract(engine, barcodeEngine)` 同样支持选择，Kotlin 默认参数与 Java 重载均可用。

选择未集成的后端时，`lastError` 为 `EngineUnavailableException`，扫描暂停且不自动回退；仅检查当前配置实际使用的后端，纯条码不要求 OCR 模块。换引擎需重新 `configure`，会取消旧帧、清除候选票和待交付结果，并在后台释放旧实现。Google OCR 使用 bundled 中文模型 16.0.1；ML Kit 条码使用 bundled 模型 17.3.0，首用不等待模型下载。Android Google 提供真实行置信度，继续采用高分直出／低分多帧确认；iOS Google 无行置信度，统一多帧确认。两端 Google 都不做 ONNX 局部复识别。

Android 条码／二维码默认一次成功解码即返回，不再等待 OCR 的 `minimumConfirmations` 次数；同一目标仍抑制重复回调。需要多帧时可用 `confirmations[ScanKind.barcode]` / `confirmations[ScanKind.qrcode]` 覆盖。手机号、虚拟号、隐私号仍采用原有置信度与计票规则，`secretSheet` 仍需号码与条码共同满足条件。

Kotlin Demo 固定使用 zxing-cpp，全屏识别条码／二维码；条码模式相机优先请求约 1080p，保留设备支持的回退尺寸，支持点击预览对焦。Java 示例保留可选后端：`-PsmartscannerGoogle=true` 打包 OCR、`-PsmartscannerMLKitBarcode=true` 打包 ML Kit 条码，启动 Intent 的 `recognitionEngine`、`barcodeEngine` 选择实现。业务接入使用上述 API，后端仍由调用方选择。

Android `scanner-barcode` 使用官方 `io.github.zxing-cpp:android:3.1.1`，调用方继续选择 `BarcodeEngine.ZXING`。解码器接收原始分辨率灰度或 Bitmap，使用原生旋转、反色和降采样搜索；一维码需在同一帧内至少两条扫描线支持同一结果，清晰码可一帧回调。保留既有支持码制和单码输出；未获得有效解码时继续处理新帧。原 Java ZXing 仅用于测试生成条码。数值诊断通过 `performanceListener` 返回，Kotlin Demo 每秒记录 `SmartScannerBarcode`，相机实际输入尺寸记录在 `SmartScannerCamera`。配置与验收方法见 [Android 条码调优](docs/android-barcode-tuning.md)。

纯条码／二维码 + ZXing 且未请求 ROI 快照时，相机直接提供 Y 平面灰度，省去全图 Bitmap 与 RGB 转灰度；仍按视口裁剪、旋转和场景去重。混合号码识别、ML Kit 和 ROI 快照继续使用原 Bitmap 链路，运行时切换会重新绑定输入格式。诊断补充码制、定位点坐标与实际回调记录，定位信息不作为新的结果拦截条件。

连续回调用宿主中的 `ScannerView`；单次弹出用 `ScanContract` / `ScannerActivity`，ActivityResult 只返回一次。宿主销毁旧 View 时 unbind 并清除捕获 Activity 的 listener；保留的 ViewModel 持有模型和确认状态，不持有旧 View。进程死亡重新开始会话。

可选 ROI 图和自动照片返回临时 FileProvider URI，默认关闭。URI 对应 SDK cache 中的有界临时槽位；需要长期保留时由宿主复制。默认 authority 为 `${applicationId}.smartscanner.files`，自定义时同时修改 provider 声明与 `fileProviderAuthority`。

## 规则与限制

严格大于 0.95 的可靠单行候选（含电话／手机等已知字段标签）可以直出；等于阈值、混合上下文、跨行、数字纠错走不同帧计票，默认 3 次，最低质量 0.5。phone + virtual 组合也允许完整单行普通号高分直出；上下触边不单独阻止完整手机号，普通手机号横向截断、未形成三位分机的残片和隐私歧义继续阻止返回。虚拟号已读到 3～4 位分机时允许触边返回；末位单独换行且可关联时优先拼完整，末位不可见时返回已读三位，不猜测补位。

换行开关默认关闭，三个示例已显式启用。先按物理行与字段恢复主号，再解释分机；隐私区域始终参与排除。当前分机不完整或有歧义时阻止该字段；历史非隐私风险可由连续 N 帧相同、完整且无风险的号码恢复，第 N 帧即可返回。真实同字段隐私风险不能由高分或重复覆盖。漏检、票池超时或手动重扫不自动解禁；确认视觉离框会清理旧字段。每个号码独立保留窗口内票，偶发其他 OCR 结果不清空整个池，明确冲突仍撤销待回调结果。

单个推理在途、CameraX / AVFoundation 丢弃积压帧、模型复用；采样初始 200 ms，热状态提高间隔。自适应窗口基准 2 秒、上限 6 秒，单帧最大年龄独立为 2 秒。能力不足报告 processingLimited，保持采样以检测恢复。

同值的两张面单在没有可观察变化时不能自动区分，提供重新识别操作。分机完全在框外时无法推断；请将完整号码及分机放入框内。隐私面单联合识别要求条码与号码在同一 ROI 内共同出现，可扩大 ROI；不拿框外的其它面单条码与号码拼接。

详细规则见 [重构方案](docs/ocr-realtime-refactor-plan.md)、[Android 方案](docs/android-ocr-realtime-plan.md)、[构建与验收](docs/implementation-validation.md)。换行、隐私排除、字段风险状态和局部复识别的实现规则见 [实时识别调优方案](docs/ocr-realtime-tuning-plan.md)。准确率、P95、长时间真机表现需标注集及持续运行验收，不能由合成测试推定。

项目主体 MIT；移入的 PaddleOCR / Clipper 源码保留其许可证与声明，见 vendor/PaddleOCR 及模型资源内的 ThirdPartyNotices。

本轮实时优化：两端仅使用当前 `ScanConfiguration` 快照决定换行和确认次数，iOS 旧 `DetectorConfig` 属性保留但不再覆盖会话；采集去掉 30 ms 翻转门控，拍照准备期间仍观察视频风险。处理后诊断仅在显式本地调试开关启用时写入，最多 64 条、单个写任务。当前实现及限制见 [双端实现对照](docs/current-implementation-ios-android.md)。

隐私风险检查覆盖当前、待回调及仍有有效票的字段，命中后只撤销对应字段。离框使用核心持有的稳定场景基准，移动和隐私观察不逐帧覆盖；确认离框后基准与旧字段一起清理，静止面单偶发 OCR 漏检不重置。
