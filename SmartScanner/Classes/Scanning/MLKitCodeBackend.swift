import UIKit
import MLKitVision
import MLKitBarcodeScanning

final class MLKitCodeBackend: CodeBackend {
    private static let queue = DispatchQueue(label: "com.smartscanner.mlkit.barcode")
    private var scanner: BarcodeScanner?

    func decode(_ image: CGImage, options: DetecteOptions) throws -> [ScanCandidate] {
        try Self.queue.sync {
            if scanner == nil { scanner = BarcodeScanner.barcodeScanner(options: BarcodeScannerOptions(formats: .all)) }
            return try scanner!.results(in: VisionImage(image: UIImage(cgImage: image))).compactMap { code in
                guard let value = code.rawValue, !value.isEmpty else { return nil }
                let isQR = code.format == .qrCode
                guard options.contains(isQR ? .qrcode : .barcode) else { return nil }
                let formats: [(BarcodeFormat, String)] = [
                    (.qrCode,"QR_CODE"), (.code128,"CODE_128"), (.code39,"CODE_39"), (.code93,"CODE_93"),
                    (.EAN8,"EAN_8"), (.EAN13,"EAN_13"), (.UPCE,"UPC_E"), (.UPCA,"UPC_A"),
                    (.ITF,"ITF"), (.PDF417,"PDF_417"), (.aztec,"AZTEC"), (.dataMatrix,"DATA_MATRIX"), (.codaBar,"CODABAR")
                ]
                return ScanCandidate(kind: isQR ? .qrcode : .barcode, value: value, confidence: 1, direct: false,
                    box: code.frame, barcodeFormat: formats.first { $0.0 == code.format }?.1)
            }
        }
    }
}
