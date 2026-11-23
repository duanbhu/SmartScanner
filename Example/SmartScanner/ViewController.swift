import UIKit
import SmartScanner

/// Continuous SDK integration: no timer resets and no OCR text persisted to logs.
class ViewController: UIViewController, CameraScannable {
    var preview: UIView { view }
    private let scanner = ImageDetector(options: [.phoneNumber, .virtualNumber], engines: ONNXEngine(options: [.phoneNumber, .virtualNumber]))
    private let overlay = UIView()
    private let label = UILabel()
    private var lastResult = ""
    private var currentStatus = "scanning"
    private func renderStatus() {
        let text: String
        switch currentStatus {
        case "scanning": text = "正在扫描"
        case "fieldIncomplete": text = "当前号码不完整，继续识别"
        case "multipleTargets": text = "请将目标号码放在框内中央"
        default: text = currentStatus
        }
        label.text = lastResult.isEmpty ? text : "\(lastResult)\n\(text)"
    }
    private var count = 0
    private var frameCount = 0
    override func viewDidLoad() {
        super.viewDidLoad(); view.backgroundColor = .black
        let config=ScanConfiguration();config.supportsLineBreaks=true;scanner.setConfiguration(config)
        overlay.layer.borderWidth = 2; overlay.layer.borderColor = UIColor.systemGreen.cgColor; overlay.isUserInteractionEnabled = false
        label.numberOfLines = 0; label.textColor = .white; label.backgroundColor = UIColor.black.withAlphaComponent(0.65)
        label.text = "仅识别手机号／虚拟转接号\n请将完整号码及分机号放入框内"
        view.addSubview(overlay); view.addSubview(label)
        let reset = UIButton(type: .system); reset.setTitle("重新识别当前目标", for: .normal); reset.addTarget(self, action: #selector(rescan), for: .touchUpInside)
        reset.frame = CGRect(x: 22, y: 360, width: 200, height: 48); view.addSubview(reset)
        let torch = UIButton(type: .system); torch.setTitle("手电筒", for: .normal); torch.addTarget(self, action: #selector(toggleTorch), for: .touchUpInside)
        torch.frame = CGRect(x: 22, y: 420, width: 120, height: 48); view.addSubview(torch)
        scanner.hasResultReceiver = { [weak self] in self != nil }
        scanner.completion { [weak self] result in
            guard let self = self else { return }; self.count += 1
            self.lastResult = "已识别 \(self.count) 次\n\(result.virtualNumber ?? result.phone ?? "")\n\(result.confirmationMethod ?? "") · \(result.confirmationCount) 帧"
            self.renderStatus()
            NSLog("SmartScanner delivered count=%d hits=%d", self.count, result.confirmationCount)
        }
        scanner.onStatus = { [weak self] status in
            self?.currentStatus = status; self?.renderStatus()
        }
        scanner.onDiagnostic = { [weak self] info in
            guard let self = self else { return }; self.frameCount += 1
            if self.frameCount % 50 == 0 { NSLog("SmartScanner frames=%d latencyMs=%.0f candidates=%d", self.frameCount, info["latencyMs"] as? Double ?? 0, info["candidateCount"] as? Int ?? 0) }
        }
        cameraCapturer?.onRegionChange = { [weak self] in self?.scanner.rescanCurrentTarget() }
        cameraCapturer?.outputSampleBuffer { [weak self] buffer, region in self?.scanner.recognize(sampleBuffer: buffer, regionRect: region) }
    }
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        overlay.frame = CGRect(x: 22, y: view.bounds.height*0.32, width: view.bounds.width-44, height: 82)
        label.frame = CGRect(x: 22, y: view.bounds.height-220, width: view.bounds.width-44, height: 150)
        cameraCapturer?.setRegionRectInPreview(overlay.frame)
    }
    override func viewWillAppear(_ animated: Bool) { super.viewWillAppear(animated); scanner.start(); cameraCapturer?.start() }
    override func viewWillDisappear(_ animated: Bool) { super.viewWillDisappear(animated); scanner.pause(); cameraCapturer?.stop() }
    @objc private func rescan() { lastResult = ""; currentStatus = "scanning"; renderStatus(); scanner.rescanCurrentTarget() }
    private var torch = false
    @objc private func toggleTorch() { torch.toggle(); cameraCapturer?.setTorch(torch) }
}
