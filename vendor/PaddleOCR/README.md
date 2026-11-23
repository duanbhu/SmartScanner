Adapted runtime sources: PaddleOCR commit dab3fe35379033fdcb2d0e9572fac0b36c9a9ebf,
`deploy/ios_demo/PaddleOCRDemo/Engine` and `deploy/ppocr-android/ppocr-sdk`.
Upstream Apache-2.0 headers are retained. See LICENSE, NOTICE-ios and the Clipper license.
PP-OCRv6 Tiny ONNX weights and inference YAML are bundled offline on both platforms.
`SmartScanner/Assets/model-manifest.json` records their SHA-256 hashes.
Changes: SDK resource lookup, CPU session ownership, verified atomic Android model installation,
continuous camera adapters and independent number confirmation policies.
