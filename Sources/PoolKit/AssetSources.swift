import Foundation
import PoolFolderSource
@_spi(PoolCLI) public import PoolSources

@_spi(PoolCLI) extension AssetSources {
    /// The source a stored id names: `photoLibrary` for its own id, or a folder of files.
    public static func source(id: String, photoLibrary: (any AssetSource)?) throws(SourceError) -> any AssetSource {
        if let photoLibrary, photoLibrary.id == id { return photoLibrary }
        if id.hasPrefix(folderIDPrefix) {
            return try FolderSource(root: URL(filePath: String(id.dropFirst(folderIDPrefix.count))))
        }
        throw .unknownSource(id)
    }
}
