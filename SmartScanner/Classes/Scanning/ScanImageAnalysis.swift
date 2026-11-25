import UIKit

/// 两种 OCR 后端共用文字解析和场景指纹，不从边缘像素推断号码截断。
enum ScanImageAnalysis {
    static func analyze(_ lines:[ScanLine], image:CGImage, lineBreaks:Bool,phoneLineBreaks:Bool? = nil,extensionLineBreaks:Bool? = nil) -> ScanObservation {
        let bounds=CGRect(x:0,y:0,width:image.width,height:image.height)
        return NumberParser.extract(lines,lineBreaks:lineBreaks,imageBounds:bounds,phoneLineBreaks:phoneLineBreaks,extensionLineBreaks:extensionLineBreaks)
    }
    static func fingerprint(_ image: CGImage) -> SceneFingerprint {
        var bytes = [UInt8](repeating: 0, count: 128)
        let rendered = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: 16, height: 8, bitsPerComponent: 8, bytesPerRow: 16, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: 16, height: 8)); return true
        }
        return SceneFingerprint(values: rendered ? bytes.map { Double($0)/255 } : [])
    }
}
