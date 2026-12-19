import CoreGraphics
import Foundation
import ImageIO

/// Blacks out regions of an encoded capture.
enum CaptureMask {
    /// `data` with each of `rects` covered, in the coordinates of the `captured` region the image shows. The image is
    /// returned untouched when none of them is in it, and `nil` means it couldn't be masked, so it mustn't be used.
    static func cover(_ rects: [DisplayRect], of captured: DisplayRect, in data: Data) -> Data? {
        let visible = rects.filter {
            $0.width > 0 && $0.height > 0 && $0.minX < captured.maxX && $0.maxX > captured.minX
                && $0.minY < captured.maxY && $0.maxY > captured.minY
        }
        guard !visible.isEmpty else { return data }
        guard captured.width > 0, captured.height > 0,
              let source = CGImageSourceCreateWithData(data as CFData, nil), let type = CGImageSourceGetType(source),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let context = CGContext(
                  data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        let scaleX = Double(image.width) / captured.width, scaleY = Double(image.height) / captured.height
        let margin = 2.0
        for rect in visible {
            context.fill(CGRect(
                x: (rect.minX - captured.minX - margin) * scaleX,
                y: Double(image.height) - (rect.maxY - captured.minY + margin) * scaleY,
                width: (rect.width + 2 * margin) * scaleX,
                height: (rect.height + 2 * margin) * scaleY
            ))
        }
        let output = NSMutableData()
        guard let masked = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(output, type, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, masked, nil)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }
}
