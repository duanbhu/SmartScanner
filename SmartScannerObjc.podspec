Pod::Spec.new do |s|
  s.name = 'SmartScannerObjc'
  s.module_name = 'SmartScannerObjc'
  s.version = '2.0.0'
  s.summary = 'Continuous phone, privacy and extension scanning with PP-OCRv6 ONNX'
  s.homepage = 'https://github.com/duanbhu/SmartScanner'
  s.license = { :type => 'MIT', :file => 'LICENSE' }
  s.author = { 'duanbhu' => '310701836@qq.com' }
  s.source = { :git => 'https://github.com/duanbhu/SmartScanner.git', :tag => s.version.to_s }
  s.ios.deployment_target = '16.0'
  s.swift_version = '5.0'
  s.static_framework = true
  s.default_subspecs = 'ONNX'
  s.subspec 'Core' do |core|
    core.source_files = 'SmartScanner/Classes/**/*.{swift,h,m,mm,cpp,hpp}'
    core.public_header_files = 'SmartScanner/Classes/*.h', 'SmartScanner/Classes/ONNX/*.h'
    core.private_header_files = 'SmartScanner/Classes/ONNX/ThirdParty/**/*.hpp'
    core.resource_bundles = { 'SmartScanner' => ['SmartScanner/Assets/Images.xcassets', 'SmartScanner/Assets/voice_scan.caf', 'SmartScanner/Assets/Models', 'SmartScanner/Assets/model-manifest.json', 'SmartScanner/Assets/ThirdPartyNotices.txt'] }
    core.dependency 'onnxruntime-objc', '1.24.3'
    core.dependency 'Yams', '5.0.6'
    core.dependency 'OpenCV', '4.3.0'
    core.libraries = 'c++'
    core.frameworks = 'AVFoundation', 'Vision', 'CoreImage', 'CryptoKit'
    core.pod_target_xcconfig = { 'CLANG_CXX_LANGUAGE_STANDARD' => 'c++17', 'CLANG_WARN_QUOTED_INCLUDE_IN_FRAMEWORK_HEADER' => 'NO' }
  end
  ['ONNX', 'Apple', 'Google', 'Paddle'].each do |name|
    s.subspec name do |alias_spec|
      alias_spec.dependency 'SmartScannerObjc/Core'
    end
  end
end
