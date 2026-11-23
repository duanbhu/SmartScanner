// swift-tools-version: 5.9
import PackageDescription
let package = Package(name: "SmartScannerRules", platforms: [.macOS(.v13)], products: [.library(name: "SmartScannerRules", targets: ["SmartScannerRules"])], targets: [
    .target(name: "SmartScannerRules", path: "SmartScanner/Classes/Realtime", exclude: ["ScanConfiguration.swift"], sources: ["ScanCore.swift", "NumberParser.swift", "SceneFingerprint.swift", "FieldAnalysis.swift"]),
    .testTarget(name: "SmartScannerRulesTests", dependencies: ["SmartScannerRules"], path: "tests/swift")
])
