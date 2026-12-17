> 本文记录拆仓前的方案和验证环境。当前工程目录及接入方式见 [仓库首页](../README.md) 和 [3.0 迁移说明](migration-v3.md)。

# 当前实时 OCR 实现与 iOS / Android 差异

核对日期：2026-11-23。以下描述当前源码行为，区分 SDK 默认、Demo 配置和仍然存在的限制，不把设计目标写成已实现能力。本轮已落地历史风险恢复、独立计票及双端配置／采集对齐。

## 共同处理流程

视频采集 → 扫描框坐标映射与裁图 → ONNX 文本检测及识别 → 同行聚合、相邻行接续 → 号码字段解析 → 历史字段风险校验 → 高分直出或多帧确认 → pending 校验 → 主线程结果回调 → 连续去重。

两端使用同一套 PP-OCRv6 Tiny 检测和识别模型，两份 model-manifest.json 的四个 SHA-256 值一致。Android / iOS 默认文字识别走 ONNX Runtime CPU；调用方可分别通过 `scanner-google` / `/Google` 选择真正的 ML Kit（见文末补充）。SDK 内仍保留隐私号、条码和二维码能力；当前两个实时 Demo 只启用手机号、虚拟转接号。

SDK 换行默认关闭，两个 Demo 均显式开启。全屏是相机预览范围，文字 OCR 输入仍是扫描框 ROI，不是每帧识别整个预览。

## 采集、推理与资源控制

共同默认：识别间隔 200 ms；同一会话最多一个推理任务在途；模型会话复用；忙时丢弃进入识别链的新帧，不积压待推理队列。200 ms 是调度间隔，不保证每秒返回五次，也不保证一次推理只耗时 200 ms。

共同推理设置：检测最长边上限 640，limitType=max；识别 batch=1；识别最低分 0.5；ORT 推理线程数 2。推理完成后携带文字、整行置信度和文本框进入规则层。跨行／同行多块合并后，候选分数采用参与行的最低分，未实现逐个号码字符的独立置信度校准。

热状态升高后延长识别间隔；严重时暂停。帧超过默认 2000 ms 最大年龄不能返回。暂停、ROI 改变等操作会使旧 generation 的任务和回调失效。

## 号码解析

普通手机号要求完整 11 位并匹配 1[3-9] 开头。支持主号内部空格、横线等非字母间隔，不根据空格或横线直接判定分机边界。不猜补缺失的主号数字。

虚拟转接号要求完整 11 位主号加 3～4 位分机，返回格式为“主号转分机”。兼容显式转接标记、部分短分隔内容及部分无分隔情况，不能理解为所有未知分隔形式均接受。

已形成可读 3～4 位分机的虚拟号，不再仅因扫描框触边而否决。实际四位分机只读到前三位时可以返回三位；不会补猜第四位。普通手机号只有上下触边时不直接否决，横向触边仍可能产生 clipped 风险。

完整虚拟号会去掉同主号的普通手机号备选，候选按类型和值去重后再生成字段解释，防止同时产生 phone / virtual 竞争和标签变化造成的重复候选。

可识别电话标签及部分裁切标签会被去除。未知混合上下文可能保留有效候选，但不获得高分单帧直出资格。支持受限的 O/o、I/l、B、S 数字误读修正；发生修正的结果必须计票。

## 换行

开启换行后，结合相邻关系、行高比例、位置、标签及号码结构接续，最多组合三行。不从整张面单收集数字后任意拼接。

主号不足 11 位时，可由相邻续行补成完整主号。遇到地址、独立号码标签、隐私字段等会停止接续。

第一行已有主号和三位分机、下一行只有一个相邻数字时，可补成四位分机；关闭换行或下一位不可见时保留已读三位候选。跨行结果走多帧确认。

当前仍有两类硬歧义：完整主号下一行只有裸分机、缺少其他归属证据时可能被拒绝；没有有效非空分隔标记、四位后缀以 4 或 5 开头时，也会标记 ambiguous。纯空格也可能落入后一判断。不能概括为“无分隔符和所有正常跨行均已支持”。

## 隐私排除

即使不输出隐私号，仍解析其可见前缀、遮挡段和可见尾号，作为字段边界和风险证据。支持非标准遮挡长度、缺前缀、短尾号以及既有遮挡误读字符；短尾号可以成为排除证据，不生成完整隐私输出。

带星号的姓名正文，如“余**”“曹**”“客人：耗**”，已排除为电话号码隐私字段。允许的遮挡误读字符集合本身仍有启发式性质。

关联历史号码时，同时检查位置、行距、可见号段以及可用的末四位。隐私行可见数字与完整主号不相容时，不把其风险写入主号。无号段也无尾号的遮挡块不污染历史主号码。主号码当帧漏检时仍检查历史 anchor 的行距。

真实同一字段的隐私证据仍会撤销待交付事件。高分或重复次数不能覆盖这类硬风险。

## 字段风险与局部复识别

两端分别实现 FieldTracker，最多保留 32 条字段记录。字段由号码提示和空间位置关联。不同完整 11 位主号分别保留记录；不完整提示仍可按一位编辑差异关联。旧风险位置附近出现一位不同的完整主号时，单独计票且必须多帧确认。

风险包括 incompleteExtension、ambiguous、privacy、clipped。当前风险会撤销对应字段的 pending 和历史票；解释或选中字段改变只撤销失去一致性的 pending，不清除其他号码的有效票。即使字段当前未被选中，只要仍有窗口内有效票，也会参与隐私风险匹配；位置、行距、可见号段及尾号校验保持不变。参与隐私匹配不等于锁定字段，仍允许按容量淘汰。

当前帧仍有 clipped、ambiguous、incompleteExtension 等风险时不返回。当前字段无风险、号码完整、达到最低分且连续 N 个独立帧给出同一结果时，可解除历史非隐私风险；N 取当前类型的确认次数。恢复计数与号码票同步，第 N 帧即可形成事件，不再额外等待 N 帧。空帧、竞争目标、低于最低分和再次出现风险都会中断连续恢复。隐私风险不能靠高分或重复号码解除。

字段风险不单纯按时间过期。确认空画面离框（场景变化、至少三帧且持续默认 800 ms）会清空字段、票和待回调状态，即使此前没有成功返回。当前隐私字段仍在框内时不会触发离框重置；显式重扫也不解除同字段隐私风险。新会话、重新配置或容量淘汰仍可清除旧字段。

每个字段记录最多申请一次局部复识别：裁出字段并放大两倍，串行复用原模型；不能作为额外一帧计票。仅在温控、帧年龄和队列状态允许时执行，软预算最多 300 ms。实际超时后，本会话后续局部复识别会被禁用。局部结果与原可见数字或隐私证据冲突时不采用。

## 确认、去重与回调

默认高分阈值 0.95，必须严格大于。仅可靠单行、未纠错、未发生风险恢复等满足 direct 条件的普通号／虚拟号可单帧返回。等于阈值、低于阈值但不低于 0.5、跨行、纠错及恢复结果需要多帧，默认 3 次，调用方可配置为至少 2 次。

按类型和号码保存独立票；关联的字段及空间位置必须相容。A、A、B、A 中 A 可在窗口内累计三票，B 保留自己的票。字段位置明显变化、当前字段出现风险才撤销受影响票；其他号码不受连带清空。交付后只清已返回号码的票。普通计票允许间断，历史风险恢复仍要求连续清晰帧。每个号码最多保留所需 N 票，整个池最多 32 个号码；窗口外票自动失效。空帧不计票。

基础确认窗口 2000 ms，按近期耗时与帧间隔自适应扩展，最大 6000 ms。必须来自不同且尚未消费的 frameID。

多个字段时倾向扫描框中心，并对当前目标保留一定稳定性；无法明确选出一个目标时返回 multipleTargets。不会同时遍历回调所有可见手机号。

确认后先建立 pending，真正调用宿主前再次校验会话、generation、字段 revision、风险及接收者。只有实际交付才记录 delivered。连续模式继续采集，同一返回值停留时去重；换成其他号码可以继续返回。

同值重新返回可通过显式重扫，或满足“当前无号码字段及有效候选 + 场景相对稳定号码基准显著变化 + 至少三帧 + 默认持续 800 ms”的离框条件。仅 OCR 空结果不足以重置去重。场景指纹为 16×8 灰度样本，平均变化阈值 0.20。基准由核心状态机管理：首次有号码字段／候选的有效观察建立基准，成功交付后更新到该事件的图像；移动和隐私观察不逐帧覆盖。确认离框后同时清空基准，下一目标独立建立。过龄帧、取消／撤销的事件不更新基准。

rescanCurrentTarget 清确认票和返回去重，但保留字段风险。stop 后 start 建立新会话并清字段风险；重新配置也清字段记录。暂停恢复不等于全新会话。

## iOS 与 Android 的实际差异

**运行环境与接入。** iOS 最低 16，Swift / ObjC，保留 ImageDetector、CameraScannable、ObjC Session 及旧引擎名称兼容入口。Android 最低 API 26，Kotlin / Java，采用 core、onnx、camera、ui 等独立模块和 AAR。Android 内嵌 ScannerView 支持连续回调，ScanContract / ScannerActivity 强制单次模式。

**底层版本。** iOS 使用 onnxruntime-objc 1.24.3、OpenCV 4.3.0；Android 使用 onnxruntime-android 1.21.1、OpenCV 4.12.0。模型 hash 一致不代表前后处理数值和相机图像逐像素一致；本地模糊图回放已出现一端三位分机、另一端四位分机的差异。

**相机与裁图。** iOS 用 AVFoundation、BGRA、Core Image，默认 720p 竖屏，按 aspect-fill 几何映射 ROI。Android 用 CameraX，申请 1280×720，实际尺寸由设备协商；使用共享 ViewPort、RGBA stride 打包、旋转后裁 ROI。两端默认框外观相近，实际裁图链不同。

**采集门控。** iOS 已移除 30 ms 翻转定时器，采集仅受启停控制；拍照在途仍向识别层提交视频帧。两端统一由识别层间隔与单任务准入调度。Android 另使用 CameraX KEEP_ONLY_LATEST。

**配置。** 两端均以当前 ScanConfiguration 快照为准。换行只取 supportsLineBreaks；确认次数优先按类型设置，其次 minimumConfirmations，默认 3。iOS 旧 DetectorConfig 属性保留 API 兼容，但不再覆盖当前会话设置。两个 Demo 均显式开启换行。

**温控。** 两端都有 200 / 300 / 500 ms 档位及严重热暂停，但系统枚举不同。局部复识别准入也有差异：iOS nominal / fair 可尝试；Android 当前代码 thermal<=1 才尝试。Android API 26～28 没有接入 API 29 起的系统热状态监听。

**时钟。** iOS 使用视频 PTS，异常时回退 systemUptime；Android 检查传感器时间戳来源并映射到 elapsedRealtime，给未来时间加上接收时刻上界。慢帧与最大帧年龄依赖各自映射。

**生命周期。** iOS 使用通知及宿主 start / pause / stop；Android 通过 LifecycleOwner 管理相机，ScannerViewModel 保留 ScanSession，跨 Activity 重建继续持有模型和会话。

**图片与拍照。** iOS 可直接返回 UIImage，通过 prepareResult 挂接拍照；Android 返回 FileProvider Uri，并通过 needAutoPhoto / photoCapture 触发。两端拍照准备最多等待约 2 秒，迟到回调不能再次提交同一事件。

**诊断。** 普通启动均不写原始 OCR 图片／文本。iOS 通过 --smartscanner-trace 显式启用；Android 通过 SmartScannerTrace 日志开关启用。两端均记录处理后 Core、decision、票数、字段风险、cleanConfirmations 及最多 64 份每秒采样历史，另保留最新有文字 ROI 和阻止样本。文件写入独立队列，最多一份写任务在途，慢磁盘时丢弃新诊断采样。仅诊断模式持久化原始号码和图片。

**其他解码。** 文字默认 ONNX，可选 Google ML Kit；默认 iOS 条码／二维码用 Vision，选择 Google 后使用 ML Kit。Android 条码独立选择 ZXing 或 ML Kit。当前号码 Demo 未启用这些解码。

## 验证与尚未实现的目标

本轮 Swift / JVM 核心各 41 项通过，包含共享的 18 组恢复／竞争／换单时序和 11 组实际指纹输入时序。新增覆盖未选中字段隐私撤票、独立隐私不误伤、满容量可淘汰、渐进离框、静止漏检、短时变化、基准交付／取消／重置及过龄帧。原生集成、真机安装和私有图片回放结果见 implementation-validation.md 本轮记录；不以安装成功代替连续实扫验收。

仍存在：主号 OCR 丢位、同字段真实隐私证据不能由重复完整号覆盖、部分裸分机／4或5开头后缀歧义、同一字段复识别额度耗尽。上述是现有机制及已观察限制，不应把所有“清晰但不返回”都归结为同一原因。

生产准确率、真实 P95、两小时／八小时连续运行、最低系统及温控实跑尚未完成验收。现有自动化验证不替代这些指标。

## 对照源码

- iOS 调度与回调：[ImageDetector.swift](../SmartScanner/Classes/Scanning/ImageDetector.swift)
- Android 调度与回调：[ScanSession.kt](../android/scanner-camera/src/main/java/com/smartscanner/camera/ScanSession.kt)
- iOS 核心：[ScanCore.swift](../SmartScanner/Classes/Realtime/ScanCore.swift)、[FieldAnalysis.swift](../SmartScanner/Classes/Realtime/FieldAnalysis.swift)、[NumberParser.swift](../SmartScanner/Classes/Realtime/NumberParser.swift)
- Android 核心：[ScanCore.kt](../android/scanner-core/src/main/kotlin/com/smartscanner/core/ScanCore.kt)、[FieldAnalysis.kt](../android/scanner-core/src/main/kotlin/com/smartscanner/core/FieldAnalysis.kt)、[NumberParser.kt](../android/scanner-core/src/main/kotlin/com/smartscanner/core/NumberParser.kt)
- iOS 配置：[ScanConfiguration.swift](../SmartScanner/Classes/Realtime/ScanConfiguration.swift)
- 相机：[CameraCapturer.swift](../SmartScanner/Classes/CameraCapturer.swift)、[CameraController.kt](../android/scanner-camera/src/main/java/com/smartscanner/camera/CameraController.kt)


## iOS 调用方选择后端（2026-11-23 补充）

本节取代此前 Google 只是 ONNX 别名的约定。`GoogleEngine` / `GoogleEngineUpgrade` 恢复真正的 ML Kit 文字和条码识别，`ONNXEngine` / `AppleEngine` / `PaddleEngine` 保持 ONNX。调用方通过既有 `engines:` 参数或新增 `engine: ScannerEngine` 选择一个后端，未选择时默认 ONNX；不同时运行、投票融合或失败回退。一次传入多个后端明确拒绝。

`SmartScanner/Google` 和 `SmartScannerObjc/Google` 是可选依赖，固定 GoogleMLKit BarcodeScanning / TextRecognition / TextRecognitionChinese 6.0.0，沿用 MobileExt 的基线。仅 ONNX 的依赖树不包含 ML Kit。当前 Core 仍包含 ONNX，因此选 Google 不代表会移除 ONNX 包体，但 Google 扫描不加载或执行 ONNX 模型。

Google 的文本行框转换为同坐标的 ScanLine，使用相同字段解析、风险恢复和 ScanCore；ML Kit iOS 没有行置信度，文本以未知分数 0 输入，后端将计票设置的最小分置 0、高分阈值置 1，强制按调用方配置的不同帧次数确认。先校验原配置再应用后端策略，错误的配置仍报错。结果 confidenceAvailable=false，confidence=0；条码独立返回时可用标记为 true。未知分数不会伪装成 ONNX 高分直出。

ML Kit 工厂实例可能共享，所有扫描和释放在一个全局串行队列执行，不让多个页面并发调用 results(in:)。Google 不执行 ONNX 的局部放大重试，后续正常帧继续观察；两种后端共同使用单帧在途、热状态节流、生命周期取消和去重。Google 未集成时选择它返回 EngineUnavailable，reset/retry 不会把它改成 ONNX。

`.secretSheet` 的同 ROI 号码与条码要求保留。MobileExt 连扫模式须扩大 ROI；原有分步模式的 `.barcode` / `.phoneNumber` 切换继续支持。Google 后端没有承诺恢复原来全屏条码与窄 ROI 号码的跨区域拼接。Android 已补齐独立的文字及条码后端选择，见下节。


## Android 可选后端与独立条码模块

`scanner-engine-api` 是不含识别实现的公共接口。文字为 ONNX（默认）或 `scanner-google`，条码为 `scanner-barcode`（ZXing）或 `scanner-barcode-mlkit`；后两者独立加载。相机、UI、聚合 SDK 不再传递依赖 ZXing。原条码用户需显式加入一个实现模块；仅识别文字不需要条码模块。

调用 `session.configure(configuration, ScannerEngine.GOOGLE, BarcodeEngine.ZXING)` 可组合 Google OCR + ZXing；ONNX + ML Kit 条码、Google + ML Kit 也支持。单次 `ScanContract` 有对应两个构造参数，默认 ONNX + ZXing。未引入所选模块报 `EngineUnavailableException`，不会换后端；纯条码配置不检查或加载 OCR。

ML Kit 中文 OCR 16.0.1 和条码 17.3.0 均为 bundled 离线模型。Android OCR 直接使用 Text.Line 的真实置信度及 ROI 坐标，共用 NumberParser / FieldTracker / ScanCore，高分直出和低分多帧确认均保留；不能套用 iOS Google 无置信度的策略。Google 不做 ONNX 局部重试。选择 Google 不会移除当前 SDK 的 ONNX 包体，但不会加载或运行 ONNX 模型。

后端在单帧在途的 worker 上按需创建和释放；Google 同类推理跨会话串行。configure 切换任何一个实现都会创建新确认代次，旧帧和旧照片回调失效。secretSheet 继续要求所选 OCR 与条码在同一 ROI 同帧出现，不能跨不同后端或帧拼接结果。


Android 的 `configure` 在主线程应用更新时解析未指定的文字／条码后端，再基于该选择检查依赖。后台连续提交配置按主线程队列顺序继承选择；只指定一种后端时，另一种保留队列中前一次已应用的值。输入配置仍在调用线程做快照与校验，Java 重载和 Kotlin 命名参数入口保留。
