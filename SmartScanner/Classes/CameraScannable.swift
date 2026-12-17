//
//  File.swift
//
//
//  Created by Duanhu on 2024/3/21.
//

#if canImport(UIKit)
import UIKit
fileprivate var CameraCapturerContext: UInt8 = 0

public protocol CameraScannable {
    /// 预览  AVCaptureVideoPreviewLayer
    var preview: UIView { get }
    
    var cameraCapturer: CameraCapturer? { get }
}

extension CameraScannable {
    
    public var cameraCapturer: CameraCapturer? {
        if let cameraCapturer = objc_getAssociatedObject(self, &CameraCapturerContext) {
            return cameraCapturer as? CameraCapturer
        } else {
            let cameraCapturer: CameraCapturer? = CameraCapturer(preview: preview)
            objc_setAssociatedObject(self, &CameraCapturerContext, cameraCapturer, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            return cameraCapturer
        }
    }
}

fileprivate var CameraScanViewContext: UInt8 = 0
fileprivate var CameraDetectorContext: UInt8 = 0

public protocol CameraScanViewable: UIViewController, CameraScannable {
    var cameraCapturer: CameraCapturer? { get }
    
    var detector: ImageDetector { get }
    
    /// 工厂方法：创建默认识别器
    func makeDetector() -> ImageDetector
    
    /// 返回扫描结果时，是否需要拍照
    /// - Returns: 是否需要自动拍照
    func isNeedAutoTakePhoto() -> Bool
}

extension CameraScanViewable {
    public var scanView: CameraScanView {
        if let view = objc_getAssociatedObject(self, &CameraScanViewContext) as? CameraScanView {
            return view
        } else {
            let scanView = CameraScanView(frame: view.bounds)
            objc_setAssociatedObject(self, &CameraScanViewContext, scanView, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            self.view = scanView
            return scanView
        }
    }
    
    public var detector: ImageDetector {
        if let view = objc_getAssociatedObject(self, &CameraDetectorContext) as? ImageDetector {
            return view
        } else {
            let detector = makeDetector()
            objc_setAssociatedObject(self, &CameraDetectorContext, detector, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            return detector
        }
    }
    
    /// 注入自定义识别器，未注入时保持默认引擎不变
    public func setDetector(_ detector: ImageDetector) {
        if let old = objc_getAssociatedObject(self, &CameraDetectorContext) as? ImageDetector, old !== detector { old.stop() }
        objc_setAssociatedObject(self, &CameraDetectorContext, detector, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }
    
    public var preview: UIView { return scanView }
    
    /// 配置获取识别结果
    /// - Parameter completion: 识别回调
    public func configRecognize(completion: @escaping ImageDetector.CompletionHandler) {
        cameraCapturer?.outputRecognitionFrames { [weak self] buffer, textRegion, previewRegion in
            self?.detector.recognize(sampleBuffer: buffer, regionRect: textRegion, previewRegion: previewRegion)
        }
        bindResultPreparation(detector: detector)
        detector.completion(completion)
    }
    private func bindResultPreparation(detector: ImageDetector) {
        cameraCapturer?.onRegionChange = { [weak detector] in detector?.rescanCurrentTarget() }
        detector.hasResultReceiver = { [weak self] in self != nil }
        detector.prepareResult = { [weak self, weak detector] result, done in
            guard let self = self else { return }
            guard self.isNeedAutoTakePhoto() else { done(); return }
            self.cameraCapturer?.takePhoto(completion: { image in if detector?.isResultPending(result) == true { result.picture = image }; done() }, onFailure: done)
        }
    }
    public func configRecognize(detector: ImageDetector, completion: @escaping ImageDetector.CompletionHandler) {
        setDetector(detector)
        cameraCapturer?.outputRecognitionFrames { [weak self] buffer, textRegion, previewRegion in
            guard self != nil else { return }
            detector.recognize(sampleBuffer: buffer, regionRect: textRegion, previewRegion: previewRegion)
        }
        bindResultPreparation(detector: detector)
        detector.completion(completion)
    }
    
    /// 开始扫描
    public func startScanning() {
        detector.start()
        cameraCapturer?.start()
        scanView.startFlashing()
    }
    
    /// 结束扫描
    public func stopScan() {
        cameraCapturer?.stop()
        detector.releaseResources()
    }
}

#endif
