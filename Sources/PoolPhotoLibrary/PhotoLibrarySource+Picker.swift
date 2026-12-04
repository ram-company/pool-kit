#if os(iOS) || os(visionOS)
internal import Photos
internal import PhotosUI
public import UIKit

extension PhotoLibrarySource {
    /// Lets the person change which photos they share, under `limited`; does nothing otherwise. Returns
    /// when they close the picker, and then every `changes()` stream fires, so a host that indexes on
    /// a change picks the new selection up the same way. A host that offers this sets
    /// `PHPhotoLibraryPreventAutomaticLimitedAccessAlert` in its Info.plist.
    @MainActor public static func presentPicker(from controller: UIViewController) async {
        guard access == .limited else { return }
        // Only additions come back; the next pass reads the whole selection again.
        _ = await PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: controller)
        LibraryRevision.shared.advance()
        ChangeObserver.announce()
    }
}
#endif
