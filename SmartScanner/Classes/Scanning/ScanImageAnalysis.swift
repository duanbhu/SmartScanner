import UIKit

/// 两种 OCR 后端共用图像边缘检查和场景指纹，避免坐标与换单策略分叉。
enum ScanImageAnalysis {
    static func analyze(_ lines:[ScanLine], image:CGImage, lineBreaks:Bool) -> ScanObservation {
        let bounds=CGRect(x:0,y:0,width:image.width,height:image.height)
        let scale=min(1,320/Double(image.width));let w=max(1,Int(Double(image.width)*scale)),h=max(1,Int(Double(image.height)*scale))
        var bytes=[UInt8](repeating:255,count:w*h)
        let rendered=bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let c=CGContext(data:buffer.baseAddress,width:w,height:h,bitsPerComponent:8,bytesPerRow:w,space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGImageAlphaInfo.none.rawValue) else { return false }
            c.draw(image,in:CGRect(x:0,y:0,width:w,height:h));return true
        }
        let clipped=rendered ? lines.filter { BoundaryPixels.clipped(bytes,width:w,height:h,box:CGRect(x:$0.box.minX*scale,y:$0.box.minY*scale,width:$0.box.width*scale,height:$0.box.height*scale)) }.map(\.box) : []
        let horizontal=clipped.filter { BoundaryPixels.clipped(bytes,width:w,height:h,box:CGRect(x:$0.minX*scale,y:$0.minY*scale,width:$0.width*scale,height:$0.height*scale),includeVertical:false) }
        return NumberParser.extract(lines,lineBreaks:lineBreaks,imageBounds:bounds,clippedBoxes:horizontal,verticalClippedBoxes:clipped.filter { !horizontal.contains($0) })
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
