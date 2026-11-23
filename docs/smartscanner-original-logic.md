# SmartScanner 原有号码实时识别逻辑

本文从当前工作区源码静态提取，描述已有行为，不代表本次新增需求已经实现；未改动识别代码，也未重新运行原项目真机测试。

## 1. 现有调用链

`CameraCapturer → CMSampleBuffer + regionRect → ImageDetector → DetecteEngineProtocol → PhoneExtractor → RecognitionResponse → ImageDetector 确认 → DetectResult → 页面/业务回调`

- 相机采集：`SmartScanner/Classes/CameraCapturer.swift`。
- 引擎协议、目标类型和结果确认：`SmartScanner/Classes/Scanning/ImageDetector.swift`。
- 号码解析：`PhoneExtractor.swift`、`RegexPatterns.swift`、`PrefixFilter.swift`。
- 结果池：`RecognitionResponse.swift`。
- 对外结果：`DetectResult.swift`。
- 原有 UI：`ScanItViewController.swift`；自定义页面可使用 `CameraScanViewable` 或 `SmartScannerObjcScanSession`。

引擎由 subspec/编译条件或显式注入决定。不能把所有引擎的行为视为一致：高置信度直出在当前 PaddleEngine 中实现，AppleEngine、GoogleEngineUpgrade 的号码路径只入计数池。

## 2. 视频流与识别框

- 使用 AVCaptureSession + AVCaptureVideoDataOutput，配置 hd1280x720，输出竖屏 BGRA 视频帧。
- 预览使用 resizeAspectFill 填充承载视图；可由全屏扫描页承载。
- alwaysDiscardsLateVideoFrames 为 true，允许丢弃来不及处理的视频帧。
- CameraCapturer 用 0.03 秒定时器翻转采集开关；仅在允许检测、允许采集且不在拍照时传递视频帧。
- PaddleEngine 另设 0.14 秒最小 OCR 调用间隔；AppleEngine 裁剪图实时 OCR 路径设 0.2 秒间隔。
- 页面扫描框通过 setRegionRectInPreview 转换成图像识别区域。zero 表示全图；条码、二维码按引擎协议为全屏识别，文本使用识别区域。
- 原手机号页面的框宽为页面宽度减 44、高为 82，带“请将手机号靠近红线”提示、扫描线和遮罩，号码扫描时隐藏相册入口。

现有坐标转换按预览尺寸与固定图像尺寸分别缩放；重构时应重新核对 aspectFill 裁剪后的坐标映射，不能仅照搬比例公式。PaddleEngine 的 0.14 秒检查只是调用节流，并不单独保证异步推理只有一个在途任务。

## 3. 号码类型与标准化

DetecteOptions 声明了 phoneNumber、privacyNumber、virtualNumber；virtualPhone 为普通号 + 虚拟号；secretSheet 为条码 + 隐私号 + 普通号。

- 普通手机号：11 位，满足 `1[3-9]\d{9}`；支持 3-4-4 格式中的空格、短横线，输出时去除这些分隔符。
- 虚拟号：本项目特指“11 位手机号 + 3～4 位分机号”，统一输出为“手机号转分机号”。支持“转 / 专 / 车转 / 车专 / ext / 分机”、部分符号、空白或无分隔符等形式。
- 隐私号：支持前 3 位 + 掩码 + 后 4 位，以及掩码 + 尾号等模式；通常标准化为“前三位****后四位”或“1******后四位”。该标准化是展示规则，不表示恢复了被遮挡数字。
- 前缀过滤：过滤紧邻数字前缀，以及 YT、ZT、ST、JD、SF、TT、JT、DPK 等快递前缀，减少将运单号误判为手机号。
- OCR 文本纠错包括 O/o→0、l/I→1，以及有数字时 B→8、S→5；还将部分“转”的误识别形式统一。属于现有启发式规则，不能视为无误修正。
- 提取器用 Set 对同一份提取结果去重。

PaddleEngine 先按 OCR 行 index 排序，再尝试单行以及符合条件的相邻双行拼接，候选上限为 4；已有 4 个单行候选时不会再尝试双行。拼接要求合计数字数在 7～16 之间，对疑似地址行增加限制。

PaddleEngine 会从普通号集合中移除已识别虚拟号的主号；virtualPhone 模式中出现分机线索时，延后普通号的提前结束，优先尝试提取完整虚拟号。

## 4. 高置信度直出

当前 PaddleEngine 写入 highConfidenceDirectResult，原 ImageDetector 优先消费。

- 固定门槛为置信度 >= 0.95，调用方目前不能配置。
- 最终号码必须能在至少一条原始单行的提取结果中找到；只靠跨行拼接成立的号码不直出。
- phoneNumber、privacyNumber、virtualNumber 单类型可分别直出。
- virtualPhone 组合仅允许虚拟号直出；普通手机号仍走计数确认。

当前实现使用本帧所有 OCR 行的最大置信度，而非最终返回号码对应行的置信度。单行证据也只是最终集合存在交集，未将分数、证据、选中的号码绑定为同一个候选。重构应保留“高置信度直出”的意图，并修正候选与分数的关联。

## 5. 计数池确认

RecognitionResponse 为普通号、隐私号、虚拟号分别维护 NSCountedSet，不要求连续出现。

注意：`mostElement(max:)` 实际条件是 `count > max`，不是 `count >= max`。

- 仅普通手机号：传入 max=3，实际第 4 次命中才能返回。
- virtualPhone 中的普通手机号：传入 max=2，实际第 3 次命中才能返回。
- virtualPhone 中的虚拟号：传入 virtualNumberMinimum，默认 2，实际默认第 3 次命中才能返回；只有这个次数配置对调用方开放。
- secretSheet：条码先达到 3 次，再要求普通号或隐私号达到 3 次，组合返回。
- 多个候选均达标时，mostElement 返回集合遍历遇到的第一个，不保证最高频、最高置信度或最靠近框中心。

原 ImageDetector 没有 privacyNumber 单类型和 virtualNumber 单类型的计数处理函数：这两类单类型在 Paddle 高置信度直出之外，没有低置信度累计返回分支。OptionSet 虽允许组合，Detector 实际主要按几种固定组合做相等判断，不支持任意组合都自动生效。

纯号码扫描没有候选过期窗口。cleanAll 在成功回调、reset 等路径清空池；条码/二维码相关路径另外包含换码清理和约 500 ms 检查，不能当成纯号码池的通用过期机制。

计数池本身不携带 frameID，也未跨多个引擎做同帧去重。因此累计次数不能在所有接入方式下严格解释为“不同采集帧出现次数”。

## 6. 成功回调与生命周期

- DetectResult 包含 phone、privacyNumber、virtualNumber、barcode、qrcode、picture、cropImage；不包含对外置信度、命中次数或确认方式。
- phoneNo() 优先取普通号，否则取隐私号；phoneOrVirtual() 优先取普通号，否则取虚拟号。
- 原 ImageDetector.stop 仅清空池并在主线程回调，没有完成锁，也不直接停止相机。
- 原 ScanItViewController 成功后震动、回调、关闭页面；页面离开时停止扫描并释放引擎资源。
- 原 ScanItViewController 的 phone 页面使用 phoneOrVirtual()，不会将只有 privacyNumber 的结果作为成功结果向业务返回。
- 可选成功后自动拍照，并将照片写入 picture；拍照失败仍返回已识别号码。
- reset 会更新识别类型、清空池并通知引擎；CameraCapturer.start/stop 不等价于 Detector.reset。

ImageDetectorUpgrade 是另一路显式接入的试点实现：有完成锁，成功后阻止继续识别，reset 后可重扫；但它目前没有消费 highConfidenceDirectResult，不能同时获得原 ImageDetector 的 Paddle 直出行为。

## 7. 对新需求的复用边界

可复用：全屏视频采集与扫描框的交互、号码业务定义、格式标准化、前缀过滤、分机优先、高置信度直出与累计确认的总体流程、现有 DetectResult 及 Swift/ObjC 接入层。

需要统一实现：按候选绑定置信度、阈值和各类型命中次数可配置、明确达到 N 次即返回、按不同采集帧计数、候选窗口过期、单独隐私号/虚拟号与组合支持、每会话一次成功回调、在途推理串行化及生命周期清理。

当前源码还存在一个独立接入问题：CameraScannable.swift 的 SMARTSCANNER_PADDLE_ENGINE 工厂分支 return 已被注释。此处仅记录，未修改，也未据此推断当前安装的 Demo 使用该工厂；此前运行的官方 Demo 与 SmartScanner 原项目是两套代码。
