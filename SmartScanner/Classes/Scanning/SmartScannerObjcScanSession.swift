//
//  SmartScannerObjcScanSession.swift
//  SmartScanner
//
//  Created by Codex on 2026/4/7.
//

import UIKit

@objc(SmartScannerObjcScanSession)
@objcMembers
public final class SmartScannerObjcScanSession: NSObject {
    private let cameraCapturer: CameraCapturer
    public let preview: UIView

    public var needAutoPhoto = false

    private var detector: ImageDetector
    private var resultHandler: ((DetectResult) -> Void)?

    public convenience init?(preview: UIView, detectOptions: Int) {
        self.init(preview:preview, detectOptions:detectOptions, engine:.onnx)
    }

    public init?(preview: UIView, detectOptions: Int, engine: ScannerEngine) {
        guard let cameraCapturer = CameraCapturer(preview: preview) else {
            return nil
        }

        self.preview = preview
        self.cameraCapturer = cameraCapturer
        self.detector = ImageDetector(options:DetecteOptions(rawValue:detectOptions), engine:engine)
        super.init()
        bindRecognizer()
    }

    public var lastError: NSError? { detector.lastError }

    public func setResultHandler(_ handler: ((DetectResult) -> Void)?) {
        resultHandler = handler
    }

    public func setDetector(_ detector: ImageDetector) {
        self.detector.stop()
        self.detector = detector
        bindRecognizer()
    }

    @objc(setDetectOptionsRawValue:)
    public func setDetectOptions(_ detectOptionsRawValue: Int) {
        detector.reset(detecteOptions: DetecteOptions(rawValue: detectOptionsRawValue))
    }

    public func start() {
        detector.start()
        cameraCapturer.start()
    }

    public func stop() {
        cameraCapturer.stop()
        detector.releaseResources()
    }

    @objc(setTorchOpen:)
    public func setTorchOpen(_ isOpen: Bool) {
        cameraCapturer.setTorch(isOpen)
    }

    @objc(setRegionRectInPreview:)
    public func setRegionRectInPreview(_ regionRect: CGRect) {
        cameraCapturer.setRegionRectInPreview(regionRect)
    }

    @objc(setAppleRegionRectInPreview:)
    public func setAppleRegionRectInPreview(_ regionRect: CGRect) {
        cameraCapturer.setRegionRectInPreview(regionRect, for: .appleNative)
    }

    @objc(takePhotoWithSound:completion:)
    public func takePhoto(withSound isSound: Bool, completion: ((UIImage) -> Void)?) {
        cameraCapturer.takePhoto(isSound: isSound, completion: completion)
    }

    /// 带失败回调的拍照：采集失败、在途请求过多、照片解码失败或会话异常时触发 failure。
    /// 旧的两参数版本在失败时 completion 静默不回调，建议新接入方使用本方法。
    @objc(takePhotoWithSound:completion:failure:)
    public func takePhoto(withSound isSound: Bool,
                          completion: ((UIImage) -> Void)?,
                          failure: (() -> Void)?) {
        cameraCapturer.takePhoto(isSound: isSound, completion: completion, onFailure: failure)
    }

    private func bindRecognizer() {
        cameraCapturer.onRegionChange = { [weak self] in self?.detector.rescanCurrentTarget() }
        cameraCapturer.outputSampleBuffer { [weak self] buffer, regionRect in
            guard let self = self else { return }
            self.detector.recognize(sampleBuffer: buffer, regionRect: regionRect)
        }

        detector.hasResultReceiver = { [weak self] in self?.resultHandler != nil }
        detector.prepareResult = { [weak self] result, done in
            guard let self = self else { return }
            guard self.needAutoPhoto else { done(); return }
            self.cameraCapturer.takePhoto(completion: { [weak self] image in if self?.detector.isResultPending(result) == true { result.picture = image }; done() }, onFailure: done)
        }
        detector.completion { [weak self] result in self?.resultHandler?(result) }
    }
    public func setConfiguration(_ configuration: ScanConfiguration) { detector.setConfiguration(configuration) }
    public func setStatusHandler(_ handler: ((String) -> Void)?) { detector.onStatus = handler }
    public func setDiagnosticHandler(_ handler: (([String: Any]) -> Void)?) { detector.onDiagnostic = handler }
    public func pause() { detector.pause(); cameraCapturer.stop() }
    public func resume() { detector.resume(); cameraCapturer.start() }
    public func rescanCurrentTarget() { detector.rescanCurrentTarget() }
}
