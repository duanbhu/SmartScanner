import Vision

final class VisionCodeBackend: CodeBackend {
    func decode(_ image: CGImage, options: DetecteOptions) throws -> [ScanCandidate] {
        let request = VNDetectBarcodesRequest()
        try VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap { code in
            guard let value = code.payloadStringValue, !value.isEmpty else { return nil }
            let isQR = code.symbology == .qr
            guard options.contains(isQR ? .qrcode : .barcode) else { return nil }
            let box = code.boundingBox
            let rect = CGRect(x: box.minX*CGFloat(image.width), y: (1-box.maxY)*CGFloat(image.height),
                              width: box.width*CGFloat(image.width), height: box.height*CGFloat(image.height))
            let formats: [VNBarcodeSymbology: String] = [
                .qr: "QR_CODE", .code128: "CODE_128", .code39: "CODE_39", .code93: "CODE_93",
                .ean8: "EAN_8", .ean13: "EAN_13", .upce: "UPC_E", .itf14: "ITF",
                .i2of5: "ITF", .pdf417: "PDF_417", .aztec: "AZTEC", .dataMatrix: "DATA_MATRIX"
            ]
            return ScanCandidate(kind: isQR ? .qrcode : .barcode, value: value, confidence: 1, direct: false,
                                 box: rect, barcodeFormat: formats[code.symbology] ?? code.symbology.rawValue)
        }
    }
}
