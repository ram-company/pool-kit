internal import CryptoKit
public import Foundation

/// How downloaded files are checked against the hash their manifest or release publishes.
public enum Checksum: Sendable {
    /// The file's SHA-256 as lowercase hex, read 4 MB at a time.
    public static func sha256(of url: URL) throws(DownloadError) -> String {
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var hasher = SHA256()
            // `read` autoreleases its buffer: without a pool, the whole file stays in memory until the caller returns.
            while try autoreleasepool(invoking: {
                guard let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty else { return false }
                hasher.update(data: chunk)
                return true
            }) { }
            return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        } catch {
            throw .failed(error.localizedDescription)
        }
    }
}
