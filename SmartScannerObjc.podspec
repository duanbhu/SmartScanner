Pod::Spec.new do |s|
  s.name = 'SmartScannerObjc'
  s.module_name = 'SmartScannerObjc'
  s.version = '3.0.0'
  s.summary = 'Realtime order, phone and barcode scanning'
  s.homepage = 'https://github.com/duanbhu/SmartScanner'
  s.license = { :type => 'MIT', :file => 'LICENSE' }
  s.author = { 'duanbhu' => '310701836@qq.com' }
  s.source = { :git => 'https://github.com/duanbhu/SmartScanner.git', :tag => s.version.to_s }
  s.ios.deployment_target = '15.5'
  s.swift_version = '5.0'
  s.static_framework = true

  s.default_subspecs = 'UI'
  s.subspec 'Core' do |core|
    core.source_files = 'SmartScanner/Classes/Realtime/{ScanCore,NumberParser,SceneFingerprint,FieldAnalysis}.swift'
  end

  s.subspec 'Session' do |session|
    session.dependency 'SmartScannerObjc/Core'
    session.source_files = 'SmartScanner/Classes/Realtime/ScanConfiguration.swift',
      'SmartScanner/Classes/Scanning/{ImageDetector,DetectResult,RealtimeRecognitionEngine,ScanImageAnalysis,ImageUtilities}.swift'
    session.frameworks = 'UIKit', 'CoreMedia', 'CoreImage'
  end

  s.subspec 'Camera' do |camera|
    camera.dependency 'SmartScannerObjc/Session'
    camera.source_files = 'SmartScanner/Classes/{CameraCapturer,CameraScannable,CameraControlable,CameraScanView,SoundUtils,NSBundle+Extensions}.swift',
      'SmartScanner/Classes/Scanning/{SmartScannerObjcScanSession,SwiftyCameraObjcCapturerBridge}.swift'
    camera.resource_bundles = { 'SmartScanner' => ['SmartScanner/Assets/Images.xcassets', 'SmartScanner/Assets/voice_scan.caf'] }
    camera.frameworks = 'AVFoundation'
  end

  s.subspec 'UI' do |ui|
    ui.dependency 'SmartScannerObjc/Camera'
    ui.source_files = 'SmartScanner/Classes/Scanning/{ScanItViewController,SwiftyCameraObjcBridge}.swift'
    ui.frameworks = 'Photos'
  end

  s.subspec 'PPOCR' do |ocr|
    ocr.dependency 'SmartScannerObjc/Session'
    ocr.source_files = 'SmartScanner/Classes/ONNX/**/*.{swift,h,m,mm,cpp,hpp}', 'SmartScanner/Classes/Scanning/PPOCRTextBackend.swift'
    ocr.public_header_files = 'SmartScanner/Classes/ONNX/*.h'
    ocr.private_header_files = 'SmartScanner/Classes/ONNX/ThirdParty/**/*.hpp'
    ocr.resource_bundles = { 'SmartScannerModels' => ['SmartScanner/Assets/Models', 'SmartScanner/Assets/model-manifest.json', 'SmartScanner/Assets/ThirdPartyNotices.txt'] }
    ocr.dependency 'onnxruntime-objc', '1.24.3'
    ocr.dependency 'Yams', '5.0.6'
    ocr.dependency 'OpenCV', '4.3.0'
    ocr.libraries = 'c++'
    ocr.frameworks = 'CryptoKit'
    ocr.pod_target_xcconfig = { 'SWIFT_ACTIVE_COMPILATION_CONDITIONS' => 'SMARTSCANNER_PPOCR', 'CLANG_CXX_LANGUAGE_STANDARD' => 'c++17', 'CLANG_WARN_QUOTED_INCLUDE_IN_FRAMEWORK_HEADER' => 'NO' }
  end

  s.subspec 'VisionBarcode' do |code|
    code.dependency 'SmartScannerObjc/Session'
    code.source_files = 'SmartScanner/Classes/Scanning/VisionCodeBackend.swift'
    code.frameworks = 'Vision'
    code.pod_target_xcconfig = { 'SWIFT_ACTIVE_COMPILATION_CONDITIONS' => 'SMARTSCANNER_VISION' }
  end

  s.subspec 'MLKitOCR' do |ocr|
    ocr.dependency 'SmartScannerObjc/Session'
    ocr.source_files = 'SmartScanner/Classes/Scanning/MLKitTextBackend.swift'
    ocr.dependency 'GoogleMLKit/TextRecognitionChinese', '9.0.0'
    ocr.pod_target_xcconfig = { 'SWIFT_ACTIVE_COMPILATION_CONDITIONS' => 'SMARTSCANNER_MLKIT_TEXT' }
  end

  s.subspec 'MLKitBarcode' do |code|
    code.dependency 'SmartScannerObjc/Session'
    code.source_files = 'SmartScanner/Classes/Scanning/MLKitCodeBackend.swift'
    code.dependency 'GoogleMLKit/BarcodeScanning', '9.0.0'
    code.pod_target_xcconfig = { 'SWIFT_ACTIVE_COMPILATION_CONDITIONS' => 'SMARTSCANNER_MLKIT_CODE' }
  end
end
