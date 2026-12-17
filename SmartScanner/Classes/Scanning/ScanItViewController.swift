//
//  ScanItViewController.swift
//  SmartScanner
//
//  Created by Duanhu on 2024/7/19.
//

import UIKit
import Photos

fileprivate var kStatusBarHeight: CGFloat {
    if #available(iOS 13.0, *) {
        let window: UIWindow? = UIApplication.shared.windows.first
        let statusBarHeight = (window?.windowScene?.statusBarManager?.statusBarFrame.height) ?? 0
        return statusBarHeight
    } else {
        // 防止界面没有出来获取为0的情况
        return UIApplication.shared.statusBarFrame.height > 0 ? UIApplication.shared.statusBarFrame.height : 44
    }
}

extension UIColor {
    static var background: UIColor = UIColor(white: 0.8, alpha: 0.6)
}

@objc(SmartScannerScanItViewController)
public class ScanItViewController: UIViewController, CameraScanViewable, CameraControlable, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
    private let scanConfiguration: ScanConfiguration
    private let isNeedAutoImage: Bool
    private let onResult: (DetectResult) -> Void
    public var onError: ((Error) -> Void)?
    public func makeDetector() -> ImageDetector { ImageDetector(configuration: scanConfiguration) }

    // MARK: - private lazy var UI
    private lazy var titleLabel: UILabel = {
        let label = UILabel()
        label.textColor = .white
        label.font = .boldSystemFont(ofSize: 18)
        return label
    }()
    
    /// 手电筒
    private lazy var torchButton: UIButton = {
        let button = UIButton(type: .custom)
        button.setImage(Icon.photoFlashlight.image?.withRenderingMode(.alwaysTemplate), for: .normal)
        button.backgroundColor = UIColor(white: 0.8, alpha: 0.4)
        button.layer.cornerRadius = 10
        button.layer.masksToBounds = true
        button.translatesAutoresizingMaskIntoConstraints = false
        button.tintColor = .white
        return button
    }()
    
    /// 相册
    private lazy var albumButton: UIButton = {
        let button = UIButton(type: .custom)
        button.setImage(Icon.photoAlbum.image, for: .normal)
        button.backgroundColor = .background
        button.layer.cornerRadius = 10
        button.layer.masksToBounds = true
        button.translatesAutoresizingMaskIntoConstraints = false
        return button
    }()
        
    public init(configuration: ScanConfiguration, isNeedAutoImage: Bool = false,
                onResult: @escaping (DetectResult) -> Void) {
        scanConfiguration = configuration.copy() as! ScanConfiguration
        self.isNeedAutoImage = isNeedAutoImage
        self.onResult = onResult
        super.init(nibName: nil, bundle: nil)
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    // MARK: - life cycle
    public override func viewDidLoad() {
        super.viewDidLoad()
        makeUI()
        bindViewModel()
    }
    
    public override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        startScanning()
    }
    
    public override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stopScan()
    }
    
    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        
        let region = scanConfiguration.options.containsText ? scanView.textScanArea(for: .withinBox) : .zero
        cameraCapturer?.setRegionRectInPreview(region)
    }
    
    // MARK: - make up
    func makeUI() {
        let topHeight = kStatusBarHeight + 44
        self.view = scanView
        
        let backButton = UIButton(frame: CGRect(x: 14, y: kStatusBarHeight, width: 40, height: 40))
        backButton.setImage(Icon.navBack.image, for: .normal)
        backButton.backgroundColor = .background
        backButton.layer.cornerRadius = 10
        backButton.layer.masksToBounds = true
        backButton.addTarget(self, action: #selector(backAction), for: .touchUpInside)
        
        scanView.addSubview(backButton)
        scanView.addSubview(titleLabel)
        
        torchButton.isEnabled = cameraCapturer?.isTorchAvailable == true
        scanView.addSubview(torchButton)
        scanView.addSubview(albumButton)
        
        torchButton.addActionBlock { [weak cameraCapturer] sender in
            sender.isSelected = !sender.isSelected
            sender.tintColor = sender.isSelected ? .black : .white
            sender.backgroundColor = sender.isSelected ? UIColor(white: 1, alpha: 0.8) : .background
            cameraCapturer?.setTorch(sender.isSelected)
        }
        
        albumButton.addActionBlock { [weak self] sender in
            self?.openPhotoAlbum()
        }
        
        NSLayoutConstraint.activate([
            albumButton.trailingAnchor.constraint(equalTo: scanView.trailingAnchor, constant: -14),
            albumButton.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -150),
            albumButton.widthAnchor.constraint(equalToConstant: 40),
            albumButton.heightAnchor.constraint(equalToConstant: 40)
        ])
        
        NSLayoutConstraint.activate([
            torchButton.leadingAnchor.constraint(equalTo: scanView.leadingAnchor, constant: 14),
            torchButton.centerYAnchor.constraint(equalTo: albumButton.centerYAnchor),
            torchButton.widthAnchor.constraint(equalTo: albumButton.widthAnchor),
            torchButton.heightAnchor.constraint(equalTo: albumButton.heightAnchor)
        ])
        
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            titleLabel.centerYAnchor.constraint(equalTo: backButton.centerYAnchor),
            titleLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor)
        ])
        
        if scanConfiguration.options.containsText {
            configTextUI(topHeight: topHeight)
        } else {
            titleLabel.text = scanConfiguration.scenario == .orderNumber ? "扫描单号" : "扫描二维码与条形码"
        }
    }
    
    func configTextUI(topHeight: CGFloat) {
        titleLabel.text = "扫一扫"
        let mixed = scanConfiguration.options.contains(.barcode)
        let promptTop = topHeight + (mixed ? 78 : 26)
        scanView.notes(notes: mixed ? "请将号码放入框内，面单条码留在画面内" : "请将完整号码及分机号放入框内", position: .top(offset: promptTop))
            .visibleArea(notesOffset: 15, width: view.bounds.width - 44, height: 82)
            .flashingLine()
            .backgroundMode(mixed ? .none : .maskClip(isFullScreen: false))
    }
    
    func bindViewModel() {
        detector.onStatus = { [weak self] status in
            guard let self else { return }
            if status == "waitingForOrderNumber" { titleLabel.text = "等待单号" }
            if status == "waitingForContactNumber" { titleLabel.text = "等待号码" }
            if status == "multipleTargets" { titleLabel.text = "请对准一张面单" }
            if let error = detector.lastError {
                titleLabel.text = error.localizedDescription
                onError?(error)
            }
        }
        if let error = detector.lastError { titleLabel.text = error.localizedDescription; onError?(error) }
        configRecognize { [weak self] ret in
            guard let self = self else { return }
            self.handle(ret: ret)
        }
    }
    
    @objc func backAction(_ sender: UIButton) {
        self.dismiss(animated: true)
    }
    
    func handle(ret: DetectResult) {
        SoundUtils.vibrate()
        onResult(ret)
        if scanConfiguration.mode == .singleShot { dismiss(animated: true) }
    }

    // MARK: - Photo Album
    private func openPhotoAlbum() {
        stopScan()
        let imagePicker = UIImagePickerController()
        imagePicker.sourceType = .photoLibrary
        imagePicker.delegate = self
        imagePicker.allowsEditing = false
        
        imagePicker.providesPresentationContextTransitionStyle = true
        imagePicker.definesPresentationContext = true
        imagePicker.modalPresentationStyle = .overCurrentContext
        
        present(imagePicker, animated: false, completion: nil)
    }
    
    public func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey : Any]) {
        picker.dismiss(animated: false, completion: nil)
        
        guard let selectedImage = info[.originalImage] as? UIImage else { startScanning(); return }
        processSelectedImage(selectedImage)
    }
    
    public func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
        picker.dismiss(animated: false, completion: nil)
        startScanning()
    }
    
    private func processSelectedImage(_ image: UIImage) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                guard let result = try await ImageDetector.recognize(image: image, configuration: scanConfiguration) else {
                    let alert = UIAlertController(title: "未识别到完整结果", message: "请选取只包含一个清晰目标的图片，或继续扫描。", preferredStyle: .alert)
                    alert.addAction(UIAlertAction(title: "继续扫描", style: .default) { [weak self] _ in
                        self?.startScanning()
                    })
                    present(alert, animated: true)
                    return
                }
                handle(ret: result)
                if scanConfiguration.mode == .singleShot { return }
            } catch { onError?(error) }
            startScanning()
        }
    }
    
    // MARK: - delegate
    public func isNeedAutoTakePhoto() -> Bool { isNeedAutoImage }
    
    // MARK: - public
    @discardableResult
    public func show(at viewController: UIViewController?) -> Self {
        providesPresentationContextTransitionStyle = true
        definesPresentationContext = true
        modalPresentationStyle = .overCurrentContext
        viewController?.present(self, animated: true)
        return self
    }
    
    @discardableResult
    public static func show(at presenter: UIViewController?, configuration: ScanConfiguration,
                            isNeedAutoImage: Bool = false, onResult: @escaping (DetectResult) -> Void) -> ScanItViewController {
        let controller = ScanItViewController(configuration: configuration, isNeedAutoImage: isNeedAutoImage, onResult: onResult)
        return controller.show(at: presenter)
    }
}
