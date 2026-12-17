#if canImport(UIKit)
public import UIKit

/// The image type the engine takes: `UIImage` on iOS, `CGImage` on macOS.
public typealias PlatformImage = UIImage

extension UIImage {
    var engineCGImage: CGImage? {
        cgImage
    }
}
#else
public import CoreGraphics

/// The image type the engine takes: `UIImage` on iOS, `CGImage` on macOS.
public typealias PlatformImage = CGImage

extension CGImage {
    var engineCGImage: CGImage? {
        self
    }
}
#endif
