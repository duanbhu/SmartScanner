//
//  ImageDetector.swift
//  MobileExt
//
//  Created by Duanhu on 2024/3/22.
//

import UIKit
import CoreMedia

@objc(SmartScannerImageDetector)
public class ImageDetector: NSObject {
    public typealias CompletionHandler = (DetectResult) -> Void
    private var engine: FrameRecognizer
    private var callback: CompletionHandler?
    private var configuration = ScanConfiguration()
    private var activeConfiguration = ScanConfiguration()
    private var core: ScanCore?
    private var active = true
    private var stopped = false
    private var manualPause = false
    private var busy = false
    private var lastDispatch = -Double.infinity
    private let admission = NSLock()
    private var admitted = false
    private typealias Frame = (sample: CMSampleBuffer, textRegion: CGRect, previewRegion: CGRect, captured: Double, generation: UInt64)
    private var pendingFrame: Frame?
    private var frameGeneration: UInt64 = 0
    private var latestCaptured = -Double.infinity
    private var sourceFrames = 0
    private var busyDrops = 0
    private var gateDrops = 0
    private var intervalDrops = 0
    private var lastArrivalMs = 0.0
    private var sourceSize = CGSize.zero
    private var diagnosticROI = CGSize.zero
    private var busySinceMs = 0.0
    private var localRetryMs = 0.0
    private var roiChanges = 0
    /// 在主线程读取。与旧 trace 不同，此摘要不包含任何识别文本或候选键。
    public var diagnosticSnapshot: [String: Any] {
        let now = ProcessInfo.processInfo.systemUptime * 1000
        admission.lock()
        var result: [String: Any] = ["sourceFrames": sourceFrames, "busyDrops": busyDrops,
            "lastFrameAgoMs": lastArrivalMs == 0 ? -1 : now - lastArrivalMs,
            "sourceWidth": sourceSize.width, "sourceHeight": sourceSize.height,
            "roiWidth": diagnosticROI.width, "roiHeight": diagnosticROI.height]
        admission.unlock()
        result.merge(["active": active, "busy": busy, "busyMs": busy ? now - busySinceMs : 0,
            "gateDrops": gateDrops, "intervalDrops": intervalDrops, "roiChanges": roiChanges,
            "intervalMs": interval, "minimumConfirmations": activeConfiguration.minimumConfirmations?.intValue ?? 3,
            "highConfidence": activeConfiguration.highConfidenceThreshold, "lineBreaks": activeConfiguration.supportsLineBreaks,
            "status": previousStatus, "errorCode": lastError?.code ?? 0]) { _, new in new }
        if let core = core { result.merge(core.performanceMetrics) { _, new in new } }
        return result
    }
    private let retryBudget = LocalRetryBudget()
    private var cleanupTimer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var previousStatus = ""
    private var failures = 0
    // Explicit local debugging only; normal SDK use persists no OCR text or images.
    private let traceEnabled = ProcessInfo.processInfo.arguments.contains("--smartscanner-trace")
    private var lastTrace = -Double.infinity
    private let traceQueue = DispatchQueue(label:"SmartScanner.LocalTrace",qos:.utility)
    private var traceBusy=false
    private var traceHistory: [[String:Any]] = []
    private func trace(_ observation:ScanObservation, image:UIImage?, ticket:ScanTicket, event:ScanEvent?, now:Double) {
        guard traceEnabled,!traceBusy,now-lastTrace>=1000,let core=core else { return };lastTrace=now;traceBusy=true
        func box(_ b:CGRect)->[Double] { [Double(b.minX),Double(b.minY),Double(b.width),Double(b.height)] }
        let row:[String:Any] = ["frame":ticket.frame,"latencyMs":now-ticket.capturedMs,"eventCreated":event != nil,"core":core.diagnosticState,
            "lines":observation.sourceLines.map { ["text":$0.text,"confidence":$0.confidence,"box":box($0.box)] },
            "fields":observation.fields.map { ["hint":$0.baseHint,"risks":$0.risks.map(\.rawValue).sorted(),"privacyOnly":$0.privacyOnly,"anchor":box($0.anchor),"values":$0.candidates.map(\.value)] }]
        let meaningful = !observation.sourceLines.isEmpty
        traceQueue.async { [self] in
            defer { DispatchQueue.main.async { self.traceBusy=false } }
            let directory=FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0].appendingPathComponent("scanner-trace")
            do {
                try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
                traceHistory.append(row);if traceHistory.count>64 { traceHistory.removeFirst() }
                try JSONSerialization.data(withJSONObject:traceHistory,options:[.sortedKeys]).write(to:directory.appendingPathComponent("history.json"),options:.atomic)
                if meaningful && (row["core"] as? [String:Any])?["status"] as? String == "fieldIncomplete" {
                    let name = observation.candidates.isEmpty ? "blocked" : "blocked-candidate"
                    try JSONSerialization.data(withJSONObject:row,options:[.sortedKeys]).write(to:directory.appendingPathComponent(name+".json"),options:.atomic)
                    try image?.pngData()?.write(to:directory.appendingPathComponent(name+".png"),options:.atomic)
                }
                if meaningful {
                    try JSONSerialization.data(withJSONObject:row,options:[.sortedKeys]).write(to:directory.appendingPathComponent("observation.json"),options:.atomic)
                    try image?.pngData()?.write(to:directory.appendingPathComponent("roi.png"),options:.atomic)
                }
            } catch { }
        }
    }
    @objc public private(set) var lastError: NSError?
    public var onStatus: ((String) -> Void)?
    public var onDiagnostic: (([String: Any]) -> Void)?
    /// 仅在设置回调时输出，主线程调用。只记录时序与计数，不输出识别内容。
    public var onPerformanceLog: ((String) -> Void)?

    private static let numericFields = [
        "roiWidth", "roiHeight", "intervalMs", "latencyMs", "frameConversionMs", "modelLoadMs",
        "detMs", "recMs", "textTotalMs", "focusedRows", "lineRetryCount", "lineRetryMs",
        "localRetryMs", "confirmationMs", "voteMax", "lineCount", "busyDrops", "intervalDrops", "gateDrops",
        "targetCount", "riskCount", "layoutReasonCode", "layoutMs", "clearWrap", "numberRecovered"
    ]

    // 白名单仅接收数值，避免把诊断字典中的候选、截图或识别文本写入日志。
    static func frameLog(_ metrics: [String: Any], frame: UInt64, decision: String, candidates: Int) -> String {
        var fields = ["[ScannerPerf] phase=frame", "frame=\(frame)", "decision=\(decision)",
                      "candidates=\(candidates)", "thermal=\(ProcessInfo.processInfo.thermalState.rawValue)"]
        for key in numericFields {
            if let value = metrics[key] as? NSNumber, value.doubleValue.isFinite {
                fields.append("\(key)=\(value.intValue)")
            }
        }
        return fields.joined(separator: " ")
    }

    /// Opt-in mixed scanning diagnostics including decoded values. Disabled by default.
    public var onPairDiagnostic: (([String: Any]) -> Void)?
    /// 按需开启推理边界事件；默认关闭，供宿主关联拍照与进程内存采样。
    public var inferenceDiagnosticsEnabled = false
    /// Optional asynchronous photo preparation. Delivery remains cancellable until this returns.
    public var prepareResult: ((DetectResult, @escaping () -> Void) -> Void)?
    public var hasResultReceiver: (() -> Bool)?

    @objc public init(configuration: ScanConfiguration) {
        let snapshot = configuration.copy() as! ScanConfiguration
        self.configuration = snapshot
        engine = FrameRecognizer(ocr: snapshot.ocrEngine, barcode: snapshot.barcodeEngine)
        super.init()
        rebuild()
        cleanupTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.core?.cleanup(nowMs: ProcessInfo.processInfo.systemUptime*1000) }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.suspend() })
        observers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self = self, !self.manualPause, !self.stopped, ProcessInfo.processInfo.thermalState != .critical else { return }; self.active = true
        })
        observers.append(center.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            if ProcessInfo.processInfo.thermalState == .critical { self.suspend(); self.status("thermalPaused") }
            else if !self.manualPause && !self.stopped && UIApplication.shared.applicationState == .active { self.active = true; self.status("scanning") }
        })
    }
    deinit { cleanupTimer?.invalidate(); observers.forEach { NotificationCenter.default.removeObserver($0) } }
    private func main(_ work: @escaping () -> Void) { if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) } }
    private func rebuild() {
        discardPendingFrame()
        failures = 0
        lastDispatch = -Double.infinity
        do {
            if let error = engine.availabilityError { throw error }
            activeConfiguration = configuration.copy() as! ScanConfiguration
            let settings = try activeConfiguration.snapshot(providesTextConfidence: engine.providesTextConfidence)
            if let core { try core.reset(settings: settings) } else { core = try ScanCore(settings: settings) }
            lastError = nil
            active = !manualPause && !stopped && UIApplication.shared.applicationState != .background
                && ProcessInfo.processInfo.thermalState != .critical
        } catch {
            core?.invalidate()
            lastError = error as NSError; active = false
            status(lastError?.domain == "SmartScanner.EngineUnavailable" ? "engineUnavailable" : "invalidConfiguration")
        }
    }
    @objc public func setConfiguration(_ configuration: ScanConfiguration) {
        let snapshot = configuration.copy() as! ScanConfiguration
        main {
            if self.configuration.ocrEngine != snapshot.ocrEngine || self.configuration.barcodeEngine != snapshot.barcodeEngine {
                self.engine.releaseResources()
                self.engine = FrameRecognizer(ocr: snapshot.ocrEngine, barcode: snapshot.barcodeEngine)
            }
            self.configuration = snapshot
            self.rebuild()
        }
    }
    @discardableResult public func completion(_ completion: @escaping CompletionHandler) -> Self { main { self.callback = completion }; return self }
    public func recognize(sampleBuffer: CMSampleBuffer, regionRect: CGRect) {
        recognize(sampleBuffer: sampleBuffer, regionRect: regionRect, previewRegion: .zero)
    }

    /// Supply the visible preview rectangle in frame pixels for an aspect-fill preview.
    public func recognize(sampleBuffer: CMSampleBuffer, regionRect: CGRect, previewRegion: CGRect) {
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds*1000
        let captured = pts.isFinite && pts > 0 ? pts : ProcessInfo.processInfo.systemUptime*1000
        admission.lock(); latestCaptured=max(latestCaptured,captured)
        sourceFrames += 1; lastArrivalMs = ProcessInfo.processInfo.systemUptime * 1000
        if let pixel = CMSampleBufferGetImageBuffer(sampleBuffer) { sourceSize = CGSize(width: CVPixelBufferGetWidth(pixel), height: CVPixelBufferGetHeight(pixel)) }
        diagnosticROI = regionRect.size
        let frame: Frame = (sampleBuffer, regionRect, previewRegion, captured, frameGeneration)
        guard !admitted else { busyDrops += 1; pendingFrame = frame; admission.unlock(); return }
        admitted = true
        admission.unlock()
        dispatch(frame)
    }

    private func dispatch(_ frame: Frame) {
        let (sampleBuffer, regionRect, previewRegion, captured, generation) = frame
        DispatchQueue.main.async { [self] in
            guard generation == frameGeneration, active, lastError == nil, let core = core, !core.completed, !busy else {
                gateDrops += 1; releaseAdmission(); return
            }
            let age = ProcessInfo.processInfo.systemUptime*1000 - captured
            guard age <= activeConfiguration.maxFrameAgeMs else {
                onPerformanceLog?("[ScannerPerf] phase=drop decision=frameTooOld latencyMs=\(Int(age))")
                gateDrops += 1; releaseAdmission(); return
            }
            guard captured-lastDispatch >= interval else { intervalDrops += 1; releaseAdmission(); return }
            busy = true; busySinceMs = ProcessInfo.processInfo.systemUptime * 1000; localRetryMs = 0; lastDispatch = captured
            let ticket = core.ticket(capturedMs: captured); let options = activeConfiguration.options
            let engine = self.engine, settings = core.settings
            let diagnoseInference = inferenceDiagnosticsEnabled
            if diagnoseInference { onDiagnostic?(["phase": "inferenceStart", "frameID": ticket.frame, "stage": "scan"]) }
            Task.detached { [self] in
                do {
                    let output = try await engine.scan(sampleBuffer, region: regionRect, previewRegion: previewRegion, options: options, settings: settings)
                    await MainActor.run {
                        if diagnoseInference { self.onDiagnostic?(["phase": "inferenceEnd", "frameID": ticket.frame, "stage": "scan", "success": true]) }
                        self.finish(output, ticket: ticket)
                    }
                } catch {
                    await MainActor.run {
                        if diagnoseInference { self.onDiagnostic?(["phase": "inferenceEnd", "frameID": ticket.frame, "stage": "scan", "success": false]) }
                        if self.core?.accepts(ticket) == true && self.active {
                            self.onPerformanceLog?("[ScannerPerf] phase=error frame=\(ticket.frame) code=\((error as NSError).code)")
                            self.failures += 1
                            if self.failures >= 5 { self.lastError = error as NSError; self.suspend(); self.status("failed") } else { self.status("frameFailed") }
                        }
                        self.busy = false; self.releaseAdmission()
                    }
                }
            }
        }
    }
    private var interval: Double {
        let thermal = ProcessInfo.processInfo.thermalState
        return max(activeConfiguration.recognitionIntervalMs, thermal == .serious ? 500 : (thermal == .fair ? 300 : 0))
    }
    private func releaseAdmission() {
        admission.lock()
        let next = pendingFrame
        pendingFrame = nil
        admitted = next != nil
        admission.unlock()
        if let next { dispatch(next) }
    }

    private func discardPendingFrame() {
        admission.lock()
        frameGeneration &+= 1
        pendingFrame = nil
        admission.unlock()
    }
    private func finish(_ output: (ScanObservation, UIImage?, Double, SceneFingerprint), ticket: ScanTicket) {
        guard active, let core=core,core.accepts(ticket) else { busy=false;releaseAdmission();return }
        let now=ProcessInfo.processInfo.systemUptime*1000
        retryBudget.recordRegular(output.2)
        core.observeRisks(output.0,ticket:ticket,nowMs:now)
        admission.lock();let newer=latestCaptured>ticket.capturedMs && latestCaptured-lastDispatch>=interval;admission.unlock()
        if engine.supportsLocalRefinement, engine.performanceMetrics["lineRetryCount"] == nil, let request=core.retryRequest(),let image=output.1?.cgImage,
           let deadline=retryBudget.deadline(captured:ticket.capturedMs,now:now,maxAge:activeConfiguration.maxFrameAgeMs,
                                            thermalAllowed:ProcessInfo.processInfo.thermalState == .nominal || ProcessInfo.processInfo.thermalState == .fair,newerFrameReady:newer),
           core.reserveRetry(request) {
            let diagnoseInference = inferenceDiagnosticsEnabled
            let engine = self.engine, settings = core.settings
            if diagnoseInference { onDiagnostic?(["phase": "inferenceStart", "frameID": ticket.frame, "stage": "refinement"]) }
            Task.detached { [self] in
                let start=now
                let refined=try? await engine.refine(image,observation:output.0,region:request.box,settings:settings)
                let ended=ProcessInfo.processInfo.systemUptime*1000
                await MainActor.run {
                    if diagnoseInference { self.onDiagnostic?(["phase": "inferenceEnd", "frameID": ticket.frame, "stage": "refinement", "success": refined != nil]) }
                    self.localRetryMs = ended-start
                    self.retryBudget.recordLocal(ended-start)
                    let valid=self.active && self.core?.accepts(ticket)==true && self.core?.acceptsRetry(request)==true && ended<=deadline
                    self.complete((valid ? (refined ?? output.0) : output.0,output.1,output.2+(ended-start),output.3),ticket:ticket)
                }
            }
            return
        }
        complete(output,ticket:ticket)
    }
    private func complete(_ output:(ScanObservation,UIImage?,Double,SceneFingerprint),ticket:ScanTicket) {
        defer { busy = false; releaseAdmission() }
        guard active, let core = core, core.accepts(ticket) else { return }
        failures = 0
        let now = ProcessInfo.processInfo.systemUptime*1000
        let observation = output.0
        let event = core.consume(observation, ticket: ticket, nowMs: now, actualIntervalMs: interval, scene:output.3)
        trace(observation,image:output.1,ticket:ticket,event:event,now:now)
        status(core.processingLimited ?? "scanning")
        if onPerformanceLog != nil || onDiagnostic != nil || onPairDiagnostic != nil {
            var metrics = diagnosticSnapshot
            metrics.merge(engine.performanceMetrics) { _, new in new }
            metrics.merge(observation.layoutMetrics) { _, new in new }
            metrics.merge(["phase": "frame", "frameID": ticket.frame, "latencyMs": now-ticket.capturedMs,
                "inferenceMs": output.2, "windowMs": core.effectiveWindowMs, "candidateCount": core.candidateCount,
                "lineCount": observation.sourceLines.count, "confidenceMax": observation.candidates.map(\.confidence).max() ?? 0,
                "localRetryMs": localRetryMs, "ocrEngine": activeConfiguration.ocrEngine.rawValue,
                "barcodeEngine": activeConfiguration.barcodeEngine.rawValue]) { _, new in new }
            if core.settings.pairsOrderAndNumber, let trace = onPairDiagnostic {
                var detail = core.pairDiagnostics(observation)
                detail["phase"] = "frame"
                detail["frameID"] = ticket.frame
                detail["eventCreated"] = event != nil
                detail["metrics"] = metrics
                trace(detail)
            }
            onPerformanceLog?(Self.frameLog(metrics, frame: ticket.frame,
                decision: metrics["decision"] as? String ?? "unknown", candidates: observation.candidates.count))
            onDiagnostic?(metrics)
        }
        guard active, core.accepts(ticket), let event = event else { return }
        let result = DetectResult(event: event, providesTextConfidence: engine.providesTextConfidence, configuration: activeConfiguration)
        result.eventID = event.id.uuidString
        if activeConfiguration.includeROISnapshot { result.cropImage = output.1 }
        let mixed = core.settings.pairsOrderAndNumber
        let preparedAt = ProcessInfo.processInfo.systemUptime * 1000
        let deliver: () -> Void = { [weak self] in
            self?.main { [weak self] in
                guard let self = self, self.active, self.callback != nil, self.hasResultReceiver?() != false,
                      let core = self.core, core.deliver(event.id) != nil else { self?.core?.cancel(event.id); return }
                result.eventID = event.id.uuidString; result.confidence = event.candidates.map(\.confidence).min() ?? 0
                result.confidenceAvailable = self.engine.providesTextConfidence || event.candidates.allSatisfy { $0.kind == .barcode || $0.kind == .qrcode }
                result.confirmationCount = event.hits; result.confirmationMethod = event.method
                let callbackStart = ProcessInfo.processInfo.systemUptime * 1000
                self.callback?(result)
                let callbackMs = ProcessInfo.processInfo.systemUptime * 1000 - callbackStart
                if let log = self.onPerformanceLog {
                    var line = "[ScannerPerf] phase=delivery frame=\(ticket.frame) method=\(event.method) hits=\(event.hits)"
                    if let first = event.firstVoteMs {
                        line += " voteSpanMs=\(Int(ticket.capturedMs - first)) firstToCallbackMs=\(Int(callbackStart - first))"
                    }
                    log(line + " lastToCallbackMs=\(Int(callbackStart-ticket.capturedMs)) prepareMs=\(Int(callbackStart-preparedAt)) callbackMs=\(Int(callbackMs))")
                }
                if mixed {
                    self.onPairDiagnostic?(["phase": "delivery", "frameID": ticket.frame, "generation": ticket.generation,
                        "values": event.candidates.map(\.value), "frameToCallbackMs": callbackStart - ticket.capturedMs,
                        "callbackMs": callbackMs])
                }
                self.onDiagnostic?(["phase": "delivery", "frameID": ticket.frame,
                    "prepareMs": callbackStart - preparedAt, "resultAgeMs": callbackStart - ticket.capturedMs,
                    "callbackMs": callbackMs])
            }
        }
        if let prepare = prepareResult {
            prepare(result, deliver)
            DispatchQueue.main.asyncAfter(deadline: .now()+2) { deliver() }
        } else {
            // A queued result can be cancelled by lifecycle changes before the callback begins.
            DispatchQueue.main.async(execute: deliver)
        }
    }
    func isResultPending(_ result: DetectResult) -> Bool {
        guard let id = result.eventID.flatMap(UUID.init(uuidString:)) else { return false }
        return core?.isPending(id) == true
    }
    private func status(_ value: String) { if previousStatus != value { previousStatus = value; onStatus?(value) } }
    private func suspend() { active = false; discardPendingFrame(); core?.invalidate(); status("paused") }
    @objc public func start() { main {
        guard self.lastError == nil else { return }
        if self.stopped { self.core?.invalidate(resetDelivered: true, newSession: true); self.retryBudget.resetSession(); self.stopped = false }
        self.manualPause = false; self.active = ProcessInfo.processInfo.thermalState != .critical; self.status("scanning")
    } }
    @objc public func pause() { main { self.manualPause = true; self.suspend() } }
    @objc public func retry() { main { self.rebuild(); guard self.lastError == nil else { return }; self.failures = 0; self.start() } }
    @objc public func resume() { start() }
    @objc public func stop() { main { self.stopped = true; self.suspend(); self.status("stopped") } }
    @objc public func rescanCurrentTarget() { main { self.roiChanges += 1; self.discardPendingFrame(); self.core?.invalidate(resetDelivered: true, newSession: true) } }
    public func releaseResources() { stop(); engine.releaseResources() }

    public static func recognize(image: UIImage, configuration: ScanConfiguration) async throws -> DetectResult? {
        let configuration = configuration.copy() as! ScanConfiguration
        let engine = FrameRecognizer(ocr: configuration.ocrEngine, barcode: configuration.barcodeEngine)
        let settings = try configuration.snapshot(providesTextConfidence: engine.providesTextConfidence)
        return try await Task.detached {
            defer { engine.releaseResources() }
            let format = UIGraphicsImageRendererFormat.default()
            format.scale = image.scale
            let normalized = UIGraphicsImageRenderer(size: image.size, format: format).image { _ in
                image.draw(in: CGRect(origin: .zero, size: image.size))
            }
            guard let cg = normalized.cgImage else { throw NSError(domain: "SmartScanner.Frame", code: 2) }
            let observation = try await engine.recognize(cg, options: configuration.options, settings: settings)
            guard let event = try ScanCore.recognizeStill(observation, settings: settings) else { return nil }
            return DetectResult(event: event, providesTextConfidence: engine.providesTextConfidence, configuration: configuration)
        }.value
    }
}

public struct DetecteOptions: OptionSet {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    public static let qrcode        = DetecteOptions(rawValue : 1 << 0) // 二维码  不支持和文本同时识别
    public static let barcode       = DetecteOptions(rawValue : 1 << 1) // 条形码
    public static let phoneNumber   = DetecteOptions(rawValue : 1 << 2) // 手机号
    public static let privacyNumber = DetecteOptions(rawValue : 1 << 3) // 隐私号，带星号
    public static let virtualNumber = DetecteOptions(rawValue : 1 << 4) // 虚拟号-分机号
    
    /// 虚拟号+手机号
    public static let virtualPhone: DetecteOptions = [.virtualNumber, .phoneNumber]
    
    /// 识别条码与二维码
    public static let allcode: DetecteOptions = [.qrcode, .barcode]

    /// 是否需要识别文本
    public var containsText: Bool {
        return contains(.phoneNumber) || contains(.privacyNumber) || contains(.virtualNumber)
    }
}

@objc(SmartScannerDetectorConfig)
@objcMembers public class DetectorConfig: NSObject {
    
    public static let shared: DetectorConfig = .init()
    
    /// 兼容旧 API；实时扫描请使用 ScanConfiguration.supportsLineBreaks。
    public var isSupportLineBreaks = false
    
    /// 兼容旧 API；实时扫描请使用 ScanConfiguration.virtualConfirmations。
    public var virtualNumberMinimum = 2
    
    /// 是否开启打印日志， 默认为false
    public var logEnabled = false
    
    static func logPrint(_ text: String) {
        guard shared.logEnabled else { return }
        debugPrint(text)
    }
}
