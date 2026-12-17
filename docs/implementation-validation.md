> 本文记录拆仓前的方案和验证环境。当前工程目录及接入方式见 [仓库首页](../README.md) 和 [3.0 迁移说明](migration-v3.md)。

# SmartScanner 2.0 实现与验证

代码实现采用 iOS 15.1+ / Android API 26+、默认 PP-OCRv6 Tiny ONNX CPU 路径；两端另支持调用方选择可选 Google ML Kit。代码已有 Git 分支，未发布 CocoaPods / Maven，也没有经过生产准确率或长时真机验收。

## 已实现

- iOS 原入口兼容，默认及 Apple/Paddle 别名使用 ONNX；Google subspec 可选接入真正的 ML Kit。两个 podspec 均移除 Lite，默认仅 ONNX 的依赖树不含 ML Kit。Core 现在也包含 ONNX。
- Android scanner-core、scanner-engine-api、scanner-onnx、scanner-google、scanner-camera、scanner-ui、scanner-barcode、scanner-barcode-mlkit、scanner-sdk 九个模块，Kotlin / Java 示例，AAR + POM / Gradle metadata。
- 全屏预览、可配置 ROI、单推理在途、初始 200 ms 节流、模型复用、主线程回调、生命周期取消和热状态调频。
- 三类号码提取、候选独立置信度、严格阈值、不同帧计票、按类型次数、自适应窗口、字段解析、分机线索、歧义阻止、连续去重和显式重扫。示例仅启用 phone / virtual，隐私线索始终参与排除。
- session / generation / frame 标记；pending 事件在实际回调前才提交 delivered；暂停、重置、无接收者、拍照等待取消不误登记成功。
- 默认不落盘图片和 OCR 文本。可选 ROI 图与全幅照片；照片等待最多 2 秒，超时无图也返回号码，晚到结果不再次交付。
- 候选票与事件有界；周期清理过期票；视觉指纹变化用于补充离框证据，单纯 OCR 无结果不算离框。视觉阈值仍需真实视频标定。
- 主号接续与分机解释分开，兼容主号内部空格／连字符及丢失分隔符、正常折行、任意短分隔间隔；按物理行聚合 OCR 分块，排除独立隐私字段。
- 有界字段风险与 revision、pending 撤销、缺失观察不解禁、恢复后重新 N 帧确认；照片等待期间继续观察风险。同一字段主号解释改变也会撤销旧待交付结果。
- 近边不直接否决；灰度边缘笔画启发式提供具体截断疑点。单字段一次局部放大、串行共用 session、300 ms 软准入期限、超时丢弃并在本会话禁用后续局部推理。
- 版本化离线模型与字典 hash 校验；Android 原子复制至 noBackupFilesDir。iOS 从 SDK bundle 定位。

## 自动化验证

Swift 和 JVM 各 41 项核心测试，使用同一份 27 个号码样例、34 组字段样例、12 组基础时序、18 组恢复／计票时序和 11 组实际场景指纹时序样例，包含 10000 帧有界回放。覆盖阈值相等／严格大于、最低分、N=2/3、重复 frameID、700 ms 串行慢帧、固定窗口受限、扩窗保留历史票、过龄拒绝、分机线索清除、歧义、generation、pending 取消、singleShot 提交、A→B→A、视觉离框和面单共同观察。

iOS 原生集成测试共 6 项：实际加载 SDK 模型，识别合成普通号、虚拟号、隐私号及折行手机号；验证边缘检查坐标；旧四种引擎兼容类构造与会话配置隔离通过；十二张私有面单的号码区域经 ONNX、字段解析、ScanCore 多帧交付回放均得到预期目标。运行在 iOS 18.4 x86_64 模拟器。

Android 原生集成测试共 4 项：API 34 arm64 模拟器，实际 ORT / OpenCV，连续 A→B→A、停留不重发、隐私号、暂停恢复、照片待交付取消与重新确认。该测试同时使用与相机相同的 640/max、recBatchSize=1、最低分 0.5 配置，对六张面单的号码区域进行 ONNX 与字段解析回放，预期号码均在对应候选中；输入 PNG 经 hash 校验。模拟器通过不代表真机性能和温控通过。

已构建 iOS Release 示例、SmartScannerObjc 模块及旧 Apple/Google/Paddle 别名组合，Android Kotlin/Java Debug、Kotlin R8 Release 与本地 Maven 模块。Android R8 包和独立 Java 示例已在模拟器启动；空场景持续采集日志不作为号码准确率数据。

Android 根据 Camera2 时间戳来源映射单调时钟；HAL 给出未来时间时，以收到帧的时间作为上界，旧帧仍保留原有年龄并受过期检查。

## 复现命令

```bash
swift test --scratch-path /private/tmp/smartscanner-swift-build
```

```bash
cd android
JAVA_HOME=/path/to/jdk17 bash ./gradlew :scanner-core:test :sample-kotlin:assembleDebug :sample-java:assembleDebug :sample-kotlin:assembleRelease publishAllPublicationsToDistributionRepository
JAVA_HOME=/path/to/jdk17 ANDROID_SERIAL=your-device bash ./gradlew :scanner-camera:connectedDebugAndroidTest
```

```bash
cd Example
pod install
xcodebuild -workspace SmartScanner.xcworkspace -scheme SmartScanner-Example \
  -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath /private/tmp/smartscanner-ios CODE_SIGNING_ALLOWED=NO build
```

本仓库锁定的 OpenCV 4.3.0 没有 arm64 simulator 切片；使用可运行 x86_64 的 Rosetta 模拟器，或在真机上测试。以下 destination ID 需替换为本机 simctl 列出的设备：

```bash
xcodebuild -workspace SmartScanner.xcworkspace -scheme SmartScanner-Example \
  -configuration Debug \
  -destination 'platform=iOS Simulator,id=SIMULATOR_ID,arch=x86_64' \
  -derivedDataPath /private/tmp/smartscanner-ios-simulator \
  ARCHS=x86_64 'EXCLUDED_ARCHS[sdk=iphonesimulator*]=arm64' \
  CODE_SIGNING_ALLOWED=NO -parallel-testing-enabled NO test
```

```bash
python3 scripts/check_android_native.py android/sample-kotlin/build/outputs/apk/release/sample-kotlin-release-unsigned.apk
```

该检查验证 APK 内 ELF LOAD 对齐和 ZIP 对齐；Release 只包含 arm64-v8a，已通过结构检查。尚未在 16 KB page size 的 Android 系统实际运行。宿主自行打包额外 ABI / so 时必须重新检查最终 APK。

## 真机与数据验收待办

2026-11-22 按调用方要求跳过真机验证。当时 adb 没有物理设备，iPhone XR 为 unavailable；不能沿用此前官方 Demo 的真机结果作为本 SDK 验收。

2026-11-23 已将本地交付的 R8 Release 示例安装并启动于 vivo V2278A（com.smartscanner.sample.kotlin），开发签名示例安装并启动于 iPhone XR（org.cocoapods.demo）；启动命令成功且两端进程存在。该记录仅证明安装与启动，真实号码准确率、延迟、温控和耐久尚未验收。 同日按调用方要求将两端示例切换为仅输出手机号、虚拟转接号，并重新构建安装。

连接手机后：安装正式示例，允许相机，对准标注号码页，验证连续换号和固定目标不重复，再验证暂停、后台、旋转／布局、权限拒绝、手电筒、相机中断、拍照超时和异常恢复。Android 同时构建 Debug、R8 验证签名包及独立 Java 示例；本轮物理设备更新使用 Kotlin R8 包。

2 小时连续、8 小时前台耐久、30 次前后台和 100 次启停仍需实测。观察系统内存 / native heap、温度、确认延迟、重复和漏返回；不能用重启模型掩盖增长。10000 帧规则回放仅证明该规则路径有界，不证明相机／ORT 长期无泄漏。

准备独立标注集，建议至少 500 正样本与 500 负样本，覆盖反光、模糊、小字、各种分机、干扰运单和多号码视频。每个展示目标输出一行，漏返回也必须记录：

```json
{"kind":"phone","expected":"13800138000","returned":["13800138000"],"latencyMs":430}
```

负样本 expected 为 null，漏返回 returned 为 []。评估：

```bash
python3 scripts/evaluate_replay.py authorized-held-out-results.jsonl
```

脚本输出按类型的完整精确返回率、误返回率、漏返回、重复、P50/P95 和 Wilson 95% 区间。应另行标明普通工况与发热／受限工况；不得把只统计成功帧的数字当整体准确率。示例图和合成号码不是独立生产验收集。

## 已知交付边界

- iOS 12 → 15.1 是部署兼容性变更，虽然 Swift / ObjC 入口保留，低系统宿主仍需升级。
- 旧 virtualNumberMinimum 保留 API，但不参与实时会话计算；类型覆盖优先于显式通用次数，最后默认 3。换行同样只取当前会话配置，不再与旧全局配置 OR。
- 外部自定义 DetecteEngineProtocol 实现明确不支持，通过 lastError 拒绝；保留协议签名不代表可加载旧 OCR 后端。
- 单纯二维码与文本组合、非 secretSheet 的条码与文本组合明确拒绝。secretSheet 要求号码与条码同 ROI 同帧共同观察，避免跨面单拼接。
- 同值目标无可观察变化无法区分；隐私号不推断被遮挡数字，分机在 ROI 外不能恢复。
- Android 临时图片在 cache 的固定槽位，宿主需要保留时应复制；跨进程分享另行授予 URI 读权限。默认 authority 可配置。
- OpenCV 模拟器架构限制、真实准确率、P95、2／8 小时耐久与 16 KB 系统运行验收均不能由“编译通过”代替。

## 2026-11-23 调优回归记录

普通确认路径不增加 ONNX 调用。34 组字段夹具包括用户六图对应结构、195 / 159 真实主号续行、主号内空格／连字符、任意短分隔符、独立及非标准隐私号、部分分机加下一隐私行、裸跨行歧义、真实分机前导 4 / 45 / 5、OCR 分块和倾斜框。新增时序测试覆盖风险跨 40 帧及超时保留、撤销旧票／pending、复合风险逐项解除、同帧只一票、单字段一次复识别、局部耗时熔断、有界 32 字段、数字误识别不得绕过旧风险。

开发原图回放保留在本地临时目录，不将面单原图加入 SDK、Git 或发布包。iOS 在应用 Documents/replay 注入 manifest.json 和图片，Android 在测试应用 files/replay 注入；测试输出 report.json。六张图片是开发集，且号码区域由人工裁取；不是手持视频或独立生产准确率数据。

原图暴露并修复了两个规则问题：下一行残缺的小框被并入分机行，以及倾斜行框的顶部坐标不能代表阅读顺序。相邻姓名行的触边风险也改为只归属参与字段的原始行，避免框重叠误伤手机号。OCR 将“转”读成“枝”的当前样例通过短间隔和字段连续性接纳，不增加固定替换表。

vivo V2278A 上本轮 instrumentation 进程长时间未完成，已主动终止，该次记录是未完成而非测试通过；两项原生测试在 API 34 arm64 模拟器通过。物理设备相机准确率、温控与耐久仍待验收。

本轮调优后的 iOS Release 与 Android R8 包已重新安装并启动于上述 XR / vivo，Android 安装包 SHA-256 与本地交付文件一致；示例显式启用换行，仅输出手机号、虚拟转接号。

## 2026-11-23 单行不返回回归修复

修复完整单行号码误吞下一行文案、价格，以及独立隐私行检测框重叠导致号码字段被标记 privacy 的问题。隐私关联在普通号码关联完成后执行，覆盖 OCR 行顺序变化；清晰不同号码建立独立字段，原字段已知风险继续保留。

新增测试覆盖平台先 observeRisks 再 consume 的完整计票路径。Swift / JVM 各 29 项通过；iOS 原生 5 项（含六图开发集）、Android 原生 3 项通过。Android 实际 ScanSession 验证单行号码加普通文案、单行转接号加隐私行、单行普通号码加隐私行，各按三帧返回。此记录不代表真实视频准确率或耐久验收。

## 2026-11-23 Android 当前面单诊断与快速返回修复

真机抓取证实 OCR 已读出完整 11 位号码，置信度约 0.96944；原先因号码下沿暗笔画触边进入 clipped。现在上下触边不单独否决完整普通手机号，并取消 phone + virtual 同开时普通手机号强制计票的限制。高于阈值的可靠单行候选单帧返回，低分按原配置计票；横向截断、分机残片和隐私歧义继续拦截。硬裁切恢复边距由半个行高改为行高 5%，限制 2～6 像素。

Swift / JVM 各 31 项通过；iOS 原生 5 项、Android 原生 4 项通过。Android 使用从 vivo 实际扫描管线抓取的 ROI，经实际 ScanSession 回放，确认 confidence / confirmationCount=1 回调，置信度约 0.96944。该结果是实拍帧回放，不是修复后手持连续视频验收。两端修复构建已安装并启动。

Android 本地诊断仅在显式设置 log.tag.SmartScannerTrace=DEBUG 时启用，每秒覆盖应用外部私有目录 scanner-trace 的一份 ROI 和观察文本；常规扫描关闭。诊断结束已设为 INFO，并清理设备上的诊断原图及文本。开发原图、期望值和回放报告仅留本地临时目录，不加入 Git 或 SDK 发布包。

## 2026-11-23 虚拟号优先返回

按调用方允许四位分机缺失末位的要求，已读到合法主号和 3～4 位分机时，触边不再单独阻止返回；第一行三位分机加相邻下一行单个数字可拼成四位，关闭换行或末位不可见时返回已读三位。只恢复可读数字，不推测末位，不使用独立隐私行补齐。此前要求所有转接号尾段触边均阻止的策略由本条取代。

Swift / JVM 各 32 项通过。新面单完整原图局部回放返回四位分机；裁去下一行末位后，实际 Android ScanSession 以约 0.98179 置信度、confirmationCount=1 返回三位分机。完整四位跨行回放以三帧确认返回。相机原图及包含真实号码的逐帧报告只留本地临时目录。

## 2026-11-23 标签、残缺隐私行和主号折行联合回归

字段输出前统一去重，虚拟号取代它自己的主号备选，避免标签裁切时生成重复 phone 候选而误判 clipped，以及标签有无变化导致 signature 变化并反复清票。支持“话”“机号码”“机号”等裁切标签；可识别的单纯字段标签不再视为混合上下文，可靠单行高分可直出，其他上下文继续计票。

遮挡段后尾号只有 0～3 位时也保留为隐私字段，不当成新的待拼接主号；仍只对标准四位尾号形成隐私输出。正常主号从九位补成十一位后，若当前已无硬裁切等风险，可解除先前仅裁切的阻止，即使上下仍贴边；已知分机和隐私风险不能靠补成普通主号解除。

Swift / JVM 各 35 项核心测试通过，共享 27 个号码样例、34 组字段样例、12 组时序样例。Android 四项原生测试通过，另对“176-4359-26 + 换行 70”和模糊转接号图单独运行实际 ScanSession：前者返回完整普通号，逗号面单高分单帧返回，模糊图已读三位分机时按调用方认可的缺一位规则返回，不补猜末位。iOS 五项原生测试及九图原图回放通过；新增第十张模糊图的回放允许原本四位或已读三位分机，按各端模型实际输出记录。

本轮 Android 最终包已安装启动。iPhone XR 当前 unavailable，iOS 同步修复已构建；本轮最终修复尚未安装到该 iPhone，不能沿用上一轮安装记录。


## 2026-11-23 连续帧独立隐私行关联修复

静态回放能够返回，而连续帧中主号码偶发漏检、只留下相邻隐私行时，旧实现会用较宽的空间匹配把隐私风险写入历史主号码；该风险不能被正常虚拟号解除，形成持续不返回。已用双端回归复现修改前失败；现在即使主号码当帧缺失，也按历史主号码行与隐私行的中心距离判断是否为独立行，不把下方隐私行归入上方字段。同一位置隐私证据撤销 pending 的原有测试继续通过。

Swift / JVM 各 36 项、iOS 五项原生、Android 四项原生均通过。两张新增面单 Android 实际 ScanSession 回放分别为高分单帧、低分三帧返回；iOS 十二图私有回放通过。私有原图和号码报告不加入发布目录。该证据验证解析与状态修复，不等同于已验证本次真机移动视频中的全部失败原因。

Android / iOS 示例将上次结果和当前状态分开显示；恢复 scanning 时清除旧阻止提示，后续风险提示不覆盖已经返回的结果。连续去重与显式重扫规则不变。

本轮最终 iOS Release 已安装并启动于重新连接的 iPhone XR；Android R8 已更新到 vivo V2278A。安装启动与原图回放通过不代表真机长时准确率验收完成。


## 2026-11-23 换单移动中的隐私误关联与姓名误判

iPhone XR 诊断采集发现，已经识别成功的主号码记录仍可能在后续移动中获得 privacy 风险；相邻隐私行移入旧主号码位置时，仅检查行距不足以区分字段。旧解析还把“余**”“曹**”“客人：耗**”判成隐私号码字段，造成无关风险或目标竞争。

现在双端先排除不属于遮挡字符／常见误读字符的姓名正文；隐私风险关联除位置外，必须兼容可见号段和已知完整主号的可见末四位。没有号段也没有尾号的遮挡块不能污染号码记录。真实同号同位置隐私证据仍撤销 pending 并保持阻止；旧同号风险不通过简单超时清除。

修改前新增两项测试共八处断言失败；修改后 Swift / JVM 各 38 项全部通过，iOS 五项原生测试（十二张私有面单回放）、Android 四项原生测试通过。两端已构建。iOS 真机诊断也捕获到 OCR 把主号少读一位的帧，这类输入不能靠解析补猜；本次未宣称修复所有 OCR 丢字问题。

iOS 新增显式启动参数 --smartscanner-trace，仅在调试启用时每秒写一份有界的本地 ROI / 状态记录，正常启动不记录。诊断内容不加入本地分发包或 Git。


## 2026-11-23：落地优化 1、2、5

- 当前风险继续阻止；历史非隐私风险允许由连续 N 个独立、完整、无风险且达到最低分的相同结果恢复。恢复与号码计票共用 N 帧；当前风险重现立即清理该字段的票和 pending。隐私风险不接受该恢复方式。
- 完整 11 位主号不同则分开保存身份；邻近风险的一位误读号码必须多帧确认。不完整提示仍按位置和受限编辑差异关联。不同位置的同号不借用票。
- 确认池按类型、号码保存，并绑定字段／位置；A、A、B、A 可累计 A 三票，冲突撤销 pending，其他有效票保留。交付只清对应号码票；容量、单号码票数和时间窗口有界。
- 当前无号码字段和候选、场景相对最近号码观察显著变化、至少三帧且持续默认 800 ms，才清旧字段；不再要求此前曾成功返回。仅 OCR 漏检或当前隐私行仍可见不算离框。
- 双端换行／次数只取当前配置快照。iOS 删除 30 ms 翻转定时器及拍照在途的视频暂停，保留识别层间隔和单任务准入。旧全局属性保留签名但不控制实时会话。
- 双端显式本地诊断均记录 consume 后的 decision、票数、字段风险和 cleanConfirmations；64 条有界历史，独立写队列且最多一份任务。普通启动不持久化 OCR 内容。

验证：Swift / JVM 各 40 项通过；共享新增 13 组时序覆盖连续恢复、风险刷新、真实隐私不解禁、未交付前的离框、交替号码计票、风险隔离、位置切换和 N=2。iOS 原生 6 项通过，含旧全局配置不干扰快照及 12 张私有面单回放；Android 原生 4 项通过。Android Kotlin Release/R8、Kotlin Debug、Java Debug、本地 Maven 发布与 iOS Release 构建通过；签名及 Android 原生库 16 KB ELF/ZIP 结构检查通过。

已安装并启动 vivo V2278A（R8 Release）和 iPhone XR（开发签名）。vivo 诊断抓到处理后 decision，历史条数有界；测试结束已关闭临时诊断。该片段无可读号码，不代表连续换单实扫成功。未知分隔符的硬歧义判断与每字段一次复识别额度保持原策略。生产准确率、真机 P95、两小时／八小时耐久及最低系统实跑仍未验收。


## 2026-11-23：修复独立计票与渐进离框的 review 问题

隐私关联范围扩展到仍有窗口内有效票的字段；与 selected／pending 字段一起按原位置、行距、可见前缀及尾号校验。命中仅撤销该字段的票和 pending。投票字段没有加入容量淘汰保护集合，满 32 条后新字段仍可进入。

场景基准从平台协调层迁入 ScanCore，双端相机都将当前指纹交给核心。首次有效号码观察建立基准，实际交付更新；移动、隐私观察、取消事件与过龄帧不推进基准。确认空场景离框后，字段、票、pending、去重和基准一起清理。保留原 consume 接口，并新增接收指纹的重载；宿主入口及阈值无需更改。

核心验证：Swift / JVM 各 41 项通过。新增 5 组隐私／容量时序及 11 组实际指纹时序，覆盖 A、A、B、隐私 A、A 的撤票、B 不受连带清票、独立隐私行／尾号不匹配不误伤、满容量进入新号；以及交付前后渐进离框、静止漏检、短时变化、隐私仍可见、空帧计数中断、确认新目标更新基准、离框后重新建立基准、取消事件和过龄帧。

场景指纹仍是启发式：持续曝光变化与同时发生的 OCR 漏检不能保证被区分为真实离框。新增合成时序不等于真实视频准确率或耐久验收。双端构建、原生回归及安装结果由本轮交付报告记录。

本轮原生验证结果：iOS 6 项（含 12 张私有面单）、Android 4 项通过，双端 Release 构建与签名检查通过，Android 16 KB ELF／ZIP 结构检查通过。最新版已安装并启动于 iPhone XR 与 vivo V2278A；vivo 初次拒绝 USB 安装，用户允许后重试成功。交付包与本地 Maven 已同步更新。


## 2026-11-23 iOS 可选 Google ML Kit 后端

调用方通过 `ImageDetector(options:engine:)` 的 `.onnx` / `.google` 或原有 `engines:` 参数显式选择一个内建后端。GoogleEngine / GoogleEngineUpgrade 已恢复实际 ML Kit 实现，Google 依赖由 `/Google` subspec 可选引入，固定 GoogleMLKit 6.0.0；默认 `/ONNX` 不引入 ML Kit。Core 仍包含 ONNX 依赖和模型，选择 Google 时不运行或加载 ONNX 模型。

ML Kit 的 iOS TextLine 没有置信度，文本返回 confidence=0、confidenceAvailable=false；阈值不应用于未知分数，始终按调用方配置的不同帧次数确认，不伪造高分直出。共用风险、换行与去重；ML Kit 全局串行，Google 路径不做 ONNX 局部重试。未集成 Google 时明确报 EngineUnavailable，多个后端报 UnsupportedEngine，不静默回退。ObjC 会话及内置扫描页也提供后端选择。

验证：共享 Swift 核心 41 项通过。iOS 18.4 x86_64 模拟器上，双后端依赖组合的 10 项原生测试全部通过，包含实际 ML Kit 图片二维码、实际 ML Kit 视频帧文字输入和两帧确认、ONNX 模型及面单回放。恢复默认仅 ONNX 后，10 项中 8 项通过、Google 实际识别的 2 项因可选依赖未集成而跳过；明确报错和后端策略测试通过。最终示例依赖锁恢复为默认仅 ONNX。

测试 target 改为只继承宿主搜索路径并设置 BUNDLE_LOADER，避免静态 ML Kit 在宿主与测试 bundle 中加载两份，造成 NSArray 文本类型转换崩溃。Google 条码测试现显式从主线程发起，验证 SDK 后台调用 results(in:)、方法先返回且主线程异步收到结果。此轮未改动 MobileExt，也未进行新增 Google 路径的真机性能与耐久验收；原有 secretSheet 同 ROI 约束保留。


## 2026-11-23 最低部署版本调整为 iOS 15.1

SmartScanner / SmartScannerObjc 两份 podspec、示例 Podfile、Pods 生成配置，以及示例 Project / App / Tests 的 Debug / Release 均统一为 15.1。ONNX Runtime 1.24.3 的 podspec 与 arm64 预编译库 MinimumOSVersion 均为 15.1；可选 GoogleMLKit 6.0.0 的依赖要求也满足此基线。README 与当前重构方案同步更新。

同时接入 ONNX 和 Google 的 arm64 真机 Release 构建通过；产物 Info.plist 的 MinimumOSVersion 与 Mach-O LC_BUILD_VERSION 的 minos 均实查为 15.1。最终示例恢复默认仅 ONNX 的依赖锁。此记录证明部署配置和编译链接通过，不代表已在 iOS 15.1 系统真机上完成运行、性能或长时间扫描验收。MobileExt 宿主配置本轮未改动。

以 15.1 为部署目标的默认 ONNX 原生回归在 iOS 18.4 x86_64 模拟器通过：8 项通过，可选 Google 的 2 项因未集成依赖跳过，0 失败。


## 2026-11-23 Google 图片入口主线程安全修复

公开 GoogleEngine.recognize(image:completion:) 使用全局串行队列 async 执行 ML Kit 同步识别，completion 异步回主线程。缺少 Google 依赖时的空结果回调保持相同异步约定。图片 completion 在协议和两个内建实现中标注 @escaping，调用标签和结果类型不变。视频扫描流程和 iOS 15.1 部署目标保持不变。

原生回归显式在主线程直接调用 Google 图片入口，验证方法返回后才收到回调、回调在主线程、实际二维码内容正确且只完成一次；默认无 Google 依赖的构建另验证异步空结果回调。

修复验证（iOS 18.4 x86_64 模拟器，部署目标 15.1）：双后端构建共 11 项，10 项通过、无 Google 依赖专用用例 1 项跳过；恢复默认 ONNX 后 9 项通过、真实 Google 识别 2 项跳过，两组均 0 失败。主线程真实 ML Kit 二维码与缺依赖异步回调用例分别在对应构建中通过。


## Android OCR 与条码后端独立选择

新增 `scanner-engine-api`、`scanner-google`（bundled 中文 OCR 16.0.1）、`scanner-barcode-mlkit`（bundled 条码 17.3.0）。现有 `scanner-barcode` 封装 ZXing。相机和聚合 SDK 不再强制依赖条码实现，使用条码的宿主需显式添加所选模块；只识别号码不需要添加。Maven POM 实查：Google OCR 不含 ML Kit 条码依赖、ML Kit 条码不含 OCR 或 ZXing、ZXing 模块不含 ML Kit。

`ScanSession.configure` 和 `ScanContract` 可分别选择文字与条码后端；旧调用入口及结果结构保持。选择缺失模块明确报 EngineUnavailableException，stop/start、rescan 和默认 configure 不会悄悄回退。切换后端取消旧代次，后台串行释放旧实现。纯条码不检查或加载文字后端。Android Google 使用实际行置信度，保留高分直出／低分 N 帧；Google 不进入 ONNX 局部复识别。

Android API 34 arm64 模拟器原生回归：同时安装 Google OCR 和 ML Kit 条码时，共 10 项，8 项通过、缺依赖专用 2 项跳过；默认 ONNX + ZXing 时同为 10 项，8 项通过、需要 Google 的 2 项跳过，均 0 失败。覆盖真实 OCR 的两帧确认、连续去重、换号、引擎切换时旧票隔离及在途帧取消；ZXing / ML Kit 的 QR 与 Code128；ONNX / Google 与 ZXing / ML Kit 四种组合的同 ROI 隐私面单交付。隐私星号数量按各模型输出规范化，不假定 OCR 一定返回原来的四个星号。原有可选私有面单语料未注入此轮新建模拟器，不能将未执行的图片分支视作回放通过。

JVM 核心 41 项既有测试保持通过。Kotlin / Java 默认与可选后端的 Debug / R8 Release 构建、本地九模块 Maven 产物生成通过；Google OCR 与 ML Kit 条码的反射类在 R8 mapping 中保留。包含两个 ML Kit 模块的 Java arm64 Release APK 已通过全部 native ELF / ZIP 16 KB 对齐结构检查。

本轮验证为模拟器合成图与构建检查；未连接物理 Android 设备，未完成新后端的真实手持面单准确率、温控和长时间耐久验收。旧版本真机记录不代替此轮验收。


## Android 后台连续配置的后端选择修复

`ScanSession.configure` 不再在调用线程读取当前后端作为默认参数，而在主线程依次应用配置时解析未指定的后端，并在同一处检查所选依赖。只切文字后端保留当前条码后端，只切条码后端保留当前文字后端；缺依赖时依然明确报错，不回退。输入配置的快照和同步校验保留，Java 方法重载和 Kotlin 命名参数兼容。

新增 `BackendConfigurationTest` 五项确定性时序测试：主线程暂不处理更新，后台连续排队后再验证最终选择。覆盖完整隐式重配、只指定文字、只指定条码、纯条码保持 ML Kit，以及初始默认值。修改前首批四项中三项失败，分别观察到 GOOGLE 被改回 ONNX、MLKIT 被改回 ZXING；修复后五项均通过。

API 34 arm64 模拟器完整原生回归：可选 Google OCR + ML Kit 条码组合，以及默认 ONNX + ZXing 组合，各 15 项、13 项通过、2 项条件跳过，0 失败。Kotlin / Java Debug、R8 Release 与九模块本地 Maven 发布构建通过。此轮不包含新的真机验收。
