import Foundation

// MARK: - ModelAssetResources

enum ModelAssetResources {
    static func url(forResource name: String,
                    withExtension fileExtension: String,
                    subdirectory: String? = nil) -> URL? {
        installedURL(forResource: name, withExtension: fileExtension, subdirectory: subdirectory)
            ?? bundledURL(forResource: name, withExtension: fileExtension, subdirectory: subdirectory)
    }

    private static func installedURL(forResource name: String,
                                     withExtension fileExtension: String,
                                     subdirectory: String?) -> URL? {
        let fileName = "\(name).\(fileExtension)"
        for directory in ModelAssetSearchPaths.directories {
            var candidate = directory
            if let subdirectory {
                candidate.appendPathComponent(subdirectory, isDirectory: true)
            }
            candidate.appendPathComponent(fileName)
            if FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    private static func bundledURL(forResource name: String,
                                   withExtension fileExtension: String,
                                   subdirectory: String?) -> URL? {
        let fullSubdirectory = ["ModelAssets", subdirectory]
            .compactMap { $0 }
            .joined(separator: "/")

        return Bundle.module.url(
            forResource: name,
            withExtension: fileExtension,
            subdirectory: fullSubdirectory,
        ) ?? Bundle.module.url(forResource: name, withExtension: fileExtension)
    }
}
