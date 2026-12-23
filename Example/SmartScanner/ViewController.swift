import UIKit
import SmartScanner

final class ViewController: UIViewController, CameraScanViewable {
    private let scenarios: [(title: String, mode: ScanScenario)] = [
        ("仅单号", .orderNumber),
        ("单号＋手机或隐私号", .orderAndContact),
        ("单号＋手机、隐私或虚拟号", .orderAndContactWithOptionalVirtual),
        ("手机或隐私号", .contact),
        ("手机或虚拟号", .phoneOrVirtual),
        ("条码或二维码", .code)
    ]
    private var scenario: ScanScenario = .code
    private var fullScreen: Bool { scenario == .orderNumber || scenario == .code }
    private var needsPair: Bool {
        scenario == .orderAndContact || scenario == .orderAndContactWithOptionalVirtual
    }

    private let selection = UIButton(type: .system)
    private let torchButton = UIButton(type: .system)
    private let statusLabel = UILabel()
    private let resultLabel = UILabel()
    private let panel = UIView()
    private let pairPanel = UIView()
    private let orderValue = UILabel()
    private let phoneValue = UILabel()
    private let pairStatus = UILabel()
    private var standardConstraints: [NSLayoutConstraint] = []
    private var phoneConstraints: [NSLayoutConstraint] = []
    private var pairConstraints: [NSLayoutConstraint] = []
    private var hasPair = false
    private var frameCount = 0
    private let metricsQueue = DispatchQueue(label: "SmartScanner.Demo.metrics", qos: .utility)
    private let compareOCR = ProcessInfo.processInfo.arguments.contains("--compare-ocr")
    private var metricsRows: [String: [String]] = [:]
    private func logFrameMetrics(_ info: [String: Any]) {
        let file = compareOCR ? "ocr-scenario-\(scenario.rawValue).log" : "pair-performance.log"
        let keys = ["frameID", "latencyMs", "frameConversionMs", "barcodeTotalMs", "barcodeCandidates",
                    "textTotalMs", "layoutCandidateCount", "voteMax", "decisionReasonCode", "pendingCount", "localRetryMs"] +
            (compareOCR ? ["coldStart", "modelLoadMs", "lineCount", "roiWidth", "roiHeight", "inferenceMs",
                           "detMs", "detPreMs", "detInferMs", "detPostMs", "recMs", "recPreMs", "recInferMs",
                           "recPostMs", "layoutMs", "confirmationMs", "intervalMs", "generation"] : [])
        let values = keys.compactMap { key -> String? in
            guard let value = info[key] as? NSNumber else { return nil }
            return "\(key)=\(self.compareOCR ? value.stringValue : String(value.intValue))"
        }.joined(separator: " ")
        let row = compareOCR ? "thermal=\(ProcessInfo.processInfo.thermalState.rawValue) uptime=\(ProcessInfo.processInfo.systemUptime) " + values : values
        let flush = (info["pendingCount"] as? Int ?? 0) > 0 || frameCount.isMultiple(of: 4) || metricsFirstFrame
        metricsFirstFrame = false
        metricsQueue.async { [weak self] in
            guard let self else { return }
            self.metricsRows[file, default: []].append(row)
            if self.metricsRows[file, default: []].count > 300 { self.metricsRows[file]?.removeFirst() }
            guard flush, let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
            try? self.metricsRows[file]?.joined(separator: "\n").write(to: dir.appendingPathComponent(file), atomically: true, encoding: .utf8)
        }
    }
    private var metricsFirstFrame = true

    // Private cache only. Rotate two 150-record segments instead of rewriting the entire history per frame.
    private var pairRows = 0
    private func logPair(_ info: [String: Any]) {
        var row = info
        row["uptimeMs"] = ProcessInfo.processInfo.systemUptime * 1000
        row["scenario"] = scenario.rawValue
        metricsQueue.async { [weak self, row] in
            guard let self, let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first,
                  var data = try? JSONSerialization.data(withJSONObject: row) else { return }
            data.append(10)
            let url = dir.appendingPathComponent("pair-detail-\(self.pairRows / 150 % 2).jsonl")
            do {
                if self.pairRows.isMultiple(of: 150) {
                    try data.write(to: url, options: .atomic)
                } else {
                    let handle = try FileHandle(forWritingTo: url)
                    defer { try? handle.close() }
                    try handle.seekToEnd()
                    try handle.write(contentsOf: data)
                }
                self.pairRows += 1
            } catch { self.pairRows = 0 }
        }
    }

    func makeDetector() -> ImageDetector {
        ImageDetector(configuration: configuration(for: scenario))
    }

    func isNeedAutoTakePhoto() -> Bool { false }

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        buildLayout(in: scanView)
        applyScenario(scenario)

        detector.onStatus = { [weak self] status in self?.showStatus(status) }
        detector.onPairDiagnostic = { [weak self] info in self?.logPair(info) }
        detector.onDiagnostic = { [weak self] info in
            guard let self, info["phase"] as? String == "frame" else { return }
            self.frameCount += 1
            if self.needsPair || (self.compareOCR && self.scenario == .phoneOrVirtual) {
                self.logFrameMetrics(info)
            }
            if self.frameCount.isMultiple(of: 50) {
                NSLog("SmartScanner frames=%d latencyMs=%.0f candidates=%d",
                      self.frameCount, info["latencyMs"] as? Double ?? 0, info["candidateCount"] as? Int ?? 0)
            }
        }
        configRecognize { [weak self] result in self?.showResult(result) }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let region = fullScreen ? .zero : scanView.textScanArea(for: needsPair ? .nearLine : .withinBox)
        cameraCapturer?.setRegionRectInPreview(region)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if !hasPair { detector.start() }
        cameraCapturer?.start()
        torchButton.isEnabled = cameraCapturer?.isTorchAvailable == true
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        detector.pause()
        cameraCapturer?.setTorch(false)
        torchButton.isSelected = false
        cameraCapturer?.stop()
    }

    private func configuration(for scenario: ScanScenario) -> ScanConfiguration {
        let config = ScanConfiguration()
        config.scenario = scenario
        if scenario == .orderAndContact || scenario == .orderAndContactWithOptionalVirtual {
            config.mode = .singleShot
            config.parallelRecognition = true
        }
        config.allowVirtualNumber = scenario == .orderAndContactWithOptionalVirtual
        config.ocrEngine = [.orderNumber, .code].contains(scenario) ? .disabled : .ppocr
        config.barcodeEngine = [.contact, .phoneOrVirtual].contains(scenario) ? .disabled : .mlkit
        config.phoneLineBreaks = true
        config.extensionLineBreaks = true
        return config
    }

    private func buildLayout(in preview: CameraScanView) {
        let safe = preview.safeAreaLayoutGuide
        let frame = preview.areaImageView
        let prompt = preview.notesLabel
        let reset = UIButton(type: .system)

        selection.showsMenuAsPrimaryAction = true
        selection.tintColor = .white
        selection.titleLabel?.font = .systemFont(ofSize: 16, weight: .semibold)
        selection.titleLabel?.adjustsFontSizeToFitWidth = true
        selection.titleLabel?.minimumScaleFactor = 0.8

        torchButton.tintColor = .white
        torchButton.setImage(UIImage(systemName: "flashlight.off.fill"), for: .normal)
        torchButton.setImage(UIImage(systemName: "flashlight.on.fill"), for: .selected)
        torchButton.accessibilityLabel = "手电筒"
        torchButton.addTarget(self, action: #selector(toggleTorch), for: .touchUpInside)

        prompt.numberOfLines = 0
        panel.backgroundColor = UIColor(white: 0.10, alpha: 0.9)
        panel.layer.cornerRadius = 14

        statusLabel.font = .systemFont(ofSize: 14)
        statusLabel.textColor = UIColor(white: 0.85, alpha: 1)
        statusLabel.numberOfLines = 0
        resultLabel.font = .monospacedDigitSystemFont(ofSize: 19, weight: .medium)
        resultLabel.textColor = .white
        resultLabel.numberOfLines = 0
        reset.setTitle("重新识别", for: .normal)
        reset.tintColor = .white
        reset.addTarget(self, action: #selector(rescan), for: .touchUpInside)

        let resultStack = UIStackView(arrangedSubviews: [statusLabel, resultLabel, reset])
        resultStack.axis = .vertical
        resultStack.spacing = 8
        resultStack.alignment = .leading

        [selection, torchButton, panel].forEach(preview.addSubview)
        panel.addSubview(resultStack)
        [selection, torchButton, prompt, frame, panel, resultStack].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
        }
        let scanHeight = frame.heightAnchor.constraint(equalToConstant: 82)
        scanHeight.priority = .defaultHigh
        // 跟随 MobileExt 群呼的 375 宽设计稿，取框也使用这个视图的实际边界。
        let phoneHeight = frame.heightAnchor.constraint(equalTo: preview.widthAnchor, multiplier: 82.0 / 375)
        phoneHeight.priority = .defaultHigh
        preview.flashingLine()
        buildPairPanel(in: preview)
        let placement = [
            prompt.topAnchor.constraint(equalTo: torchButton.bottomAnchor, constant: 16),
            frame.topAnchor.constraint(equalTo: prompt.bottomAnchor, constant: 16),
            frame.bottomAnchor.constraint(lessThanOrEqualTo: panel.topAnchor, constant: -12)
        ]
        phoneConstraints = placement + [
            frame.centerXAnchor.constraint(equalTo: preview.centerXAnchor),
            frame.widthAnchor.constraint(equalTo: preview.widthAnchor, multiplier: 331.0 / 375),
            phoneHeight
        ]
        standardConstraints = placement + [
            frame.leadingAnchor.constraint(equalTo: prompt.leadingAnchor),
            frame.trailingAnchor.constraint(equalTo: prompt.trailingAnchor),
            scanHeight
        ]
        pairConstraints = [
            frame.topAnchor.constraint(equalTo: torchButton.bottomAnchor, constant: 25),
            frame.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 16),
            frame.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -16),
            frame.bottomAnchor.constraint(equalTo: pairPanel.topAnchor, constant: -20),
            prompt.bottomAnchor.constraint(equalTo: preview.lineImageView.topAnchor, constant: -10)
        ]
        NSLayoutConstraint.activate([
            torchButton.topAnchor.constraint(equalTo: safe.topAnchor),
            torchButton.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -12),
            torchButton.widthAnchor.constraint(equalToConstant: 44),
            torchButton.heightAnchor.constraint(equalToConstant: 44),
            selection.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
            selection.centerYAnchor.constraint(equalTo: torchButton.centerYAnchor),
            selection.trailingAnchor.constraint(lessThanOrEqualTo: torchButton.leadingAnchor, constant: -8),
            selection.heightAnchor.constraint(equalTo: torchButton.heightAnchor),
            prompt.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 22),
            prompt.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -22),
            panel.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 16),
            panel.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -16),
            panel.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -12),
            resultStack.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 16),
            resultStack.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -16),
            resultStack.topAnchor.constraint(equalTo: panel.topAnchor, constant: 12),
            resultStack.bottomAnchor.constraint(equalTo: panel.bottomAnchor, constant: -8),
            reset.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        ])
    }

    private func buildPairPanel(in preview: CameraScanView) {
        let accent = UIColor(red: 92/255, green: 125/255, blue: 1, alpha: 1)
        func row(_ title: String, value: UILabel) -> UIStackView {
            let label = UILabel()
            label.text = title
            label.textColor = UIColor(white: 0.15, alpha: 1)
            label.font = .systemFont(ofSize: 16, weight: .medium)
            label.widthAnchor.constraint(equalToConstant: 72).isActive = true
            value.font = .monospacedDigitSystemFont(ofSize: 18, weight: .medium)
            value.numberOfLines = 2
            value.lineBreakMode = .byCharWrapping
            let stack = UIStackView(arrangedSubviews: [label, value])
            stack.alignment = .center
            stack.heightAnchor.constraint(equalToConstant: 54).isActive = true
            return stack
        }
        let divider = UIView()
        divider.backgroundColor = UIColor(white: 0.9, alpha: 1)
        divider.heightAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale).isActive = true
        let next = UIButton(type: .system)
        next.setTitle("继续扫", for: .normal)
        next.titleLabel?.font = .systemFont(ofSize: 17, weight: .semibold)
        next.setTitleColor(.white, for: .normal)
        next.backgroundColor = accent
        next.layer.cornerRadius = 8
        next.heightAnchor.constraint(equalToConstant: 48).isActive = true
        next.addTarget(self, action: #selector(rescan), for: .touchUpInside)
        let phone = row("手机号", value: phoneValue)
        let content = UIStackView(arrangedSubviews: [row("运单号", value: orderValue), divider, phone, next])
        content.axis = .vertical
        content.setCustomSpacing(12, after: phone)
        pairPanel.backgroundColor = .white
        pairPanel.layer.cornerRadius = 16
        pairPanel.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        pairStatus.font = .systemFont(ofSize: 15, weight: .medium)
        pairStatus.textColor = .white
        pairStatus.textAlignment = .center
        pairStatus.numberOfLines = 2
        pairStatus.layer.shadowColor = UIColor.black.cgColor
        pairStatus.layer.shadowOpacity = 1
        pairStatus.layer.shadowRadius = 3
        pairStatus.layer.shadowOffset = .zero
        preview.addSubview(pairPanel)
        preview.addSubview(pairStatus)
        pairPanel.addSubview(content)
        [content, pairPanel, pairStatus].forEach { $0.translatesAutoresizingMaskIntoConstraints = false }
        NSLayoutConstraint.activate([
            pairPanel.leadingAnchor.constraint(equalTo: preview.leadingAnchor),
            pairPanel.trailingAnchor.constraint(equalTo: preview.trailingAnchor),
            pairPanel.bottomAnchor.constraint(equalTo: preview.bottomAnchor),
            content.topAnchor.constraint(equalTo: pairPanel.topAnchor, constant: 8),
            content.leadingAnchor.constraint(equalTo: preview.safeAreaLayoutGuide.leadingAnchor, constant: 20),
            content.trailingAnchor.constraint(equalTo: preview.safeAreaLayoutGuide.trailingAnchor, constant: -20),
            content.bottomAnchor.constraint(equalTo: preview.safeAreaLayoutGuide.bottomAnchor, constant: -12),
            pairStatus.leadingAnchor.constraint(equalTo: preview.areaImageView.leadingAnchor, constant: 10),
            pairStatus.trailingAnchor.constraint(equalTo: preview.areaImageView.trailingAnchor, constant: -10),
            pairStatus.bottomAnchor.constraint(equalTo: preview.areaImageView.bottomAnchor, constant: -16)
        ])
    }

    private func applyScenario(_ scenario: ScanScenario) {
        self.scenario = scenario
        metricsFirstFrame = true
        selection.setTitle((scenarios.first { $0.mode == scenario }?.title ?? "") + " ▾", for: .normal)
        selection.menu = UIMenu(children: scenarios.map { title, mode in
            UIAction(title: title, state: mode == scenario ? .on : .off) { [weak self] _ in
                guard let self else { return }
                self.detector.pause()
                self.applyScenario(mode)
                self.view.layoutIfNeeded()
                self.detector.setConfiguration(self.configuration(for: mode))
                self.detector.start()
                if let error = self.detector.lastError { self.statusLabel.text = error.localizedDescription; self.pairStatus.text = error.localizedDescription }
            }
        })

        switch scenario {
        case .orderNumber: scanView.notes = "请对准面单条码"
        case .orderAndContact, .orderAndContactWithOptionalVirtual: scanView.notes = "请将手机号靠近红线"
        case .contact: scanView.notes = "请对准手机号或隐私号"
        case .phoneOrVirtual: scanView.notes = "请对准手机号或虚拟号"
        case .code: scanView.notes = "请对准条码或二维码"
        }
        NSLayoutConstraint.deactivate(standardConstraints + phoneConstraints + pairConstraints)
        let singleConstraints = scenario == .phoneOrVirtual ? phoneConstraints : standardConstraints
        NSLayoutConstraint.activate(needsPair ? pairConstraints : singleConstraints)
        panel.isHidden = needsPair
        pairPanel.isHidden = !needsPair
        pairStatus.isHidden = !needsPair
        scanView.isHiddenInsideArea = !needsPair
        scanView.notesLabel.shadowColor = needsPair ? .black : nil
        scanView.notesLabel.shadowOffset = CGSize(width: 0, height: 1)
        let showMask = !fullScreen && !needsPair
        scanView.backgroundMode = showMask ? .maskClip(isFullScreen: false) : .none
        scanView.backgroundLayer.isHidden = !showMask
        scanView.areaImageView.isHidden = fullScreen
        scanView.lineImageView.isHidden = fullScreen
        view.setNeedsLayout()
        clearResult()
    }

    private func showStatus(_ status: String) {
        guard !hasPair else { return }
        switch status {
        case "scanning": statusLabel.text = "正在扫描"
        case "waitingForOrderNumber": statusLabel.text = "等待单号"
        case "waitingForContactNumber": statusLabel.text = "等待联系号码"
        case "fieldIncomplete": statusLabel.text = "号码尚未确认"
        case "multipleTargets": statusLabel.text = "请将一张目标面单放入画面"
        case "thermalPaused": statusLabel.text = "设备温度较高，扫描已暂停"
        case "paused": statusLabel.text = "扫描已暂停"
        default: statusLabel.text = detector.lastError?.localizedDescription ?? "正在扫描"
        }
        if needsPair { pairStatus.text = status == "scanning" ? "请将面单条码留在画面内" : statusLabel.text }
    }

    private let resultFeedback = UIImpactFeedbackGenerator(style: .medium)

    private func showResult(_ result: DetectResult) {
        let code = result.orderNumber ?? result.barcode ?? result.qrcode
        let number = result.virtualNumber ?? result.phone ?? result.privacyNumber
        if needsPair {
            guard !hasPair, let code, !code.isEmpty, let number, !number.isEmpty else { return }
            hasPair = true
            detector.pause()
            orderValue.text = code
            phoneValue.text = number
            orderValue.textColor = .black
            phoneValue.textColor = .black
            pairStatus.text = "已识别"
            scanView.notesLabel.isHidden = true
            scanView.lineImageView.isHidden = true
            scanView.isHiddenInsideArea = true
        } else {
            let text = [code, number].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
            guard !text.isEmpty else { return }
            resultLabel.text = text
            resultLabel.isHidden = false
            statusLabel.text = "已识别"
        }
        resultFeedback.impactOccurred()
        NSLog("SmartScanner delivered hits=%d", result.confirmationCount)
    }

    private func clearResult() {
        hasPair = false
        if needsPair {
            orderValue.text = "等待扫描运单号"
            phoneValue.text = "等待扫描联系号码"
            [orderValue, phoneValue].forEach { $0.textColor = UIColor(white: 0.43, alpha: 1) }
            scanView.lineImageView.isHidden = false
            scanView.isHiddenInsideArea = false
        }
        scanView.notesLabel.isHidden = false
        resultLabel.text = nil
        resultLabel.isHidden = true
        showStatus("scanning")
    }

    @objc private func rescan() {
        let resume = hasPair
        clearResult()
        detector.rescanCurrentTarget()
        if resume { detector.start() }
    }

    @objc private func toggleTorch() {
        torchButton.isSelected.toggle()
        cameraCapturer?.setTorch(torchButton.isSelected)
    }
}
