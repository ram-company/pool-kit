import CoreGraphics
import Foundation
@_spi(PoolCLI) import PoolCategoriesTesting
import PoolDownloadsTesting
@_spi(PoolCLI) import PoolIndexTesting
@_spi(PoolCLI) import PoolKit
@_spi(PoolCLI) import PoolPeopleTesting
import PoolSourcesTesting
import Testing

@Suite struct FaceImageTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "poolkit-face-image-\(UUID().uuidString)")
    /// A blue square where the face is, 40 px a side, on red.
    let face = PersonFace(photo: "photo", box: FaceBox(x: 0.4, y: 0.3, width: 0.2, height: 0.4))

    private func photo() throws -> (PhotoRecord, CGImage) {
        let context = try #require(CGContext(
            data: nil, width: 200, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 200, height: 100))
        context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        context.fill(CGRect(x: 80, y: 30, width: 40, height: 40))
        let date = Date(timeIntervalSince1970: 1_000)
        let record = PhotoRecord(
            id: "photo", source: "photos", contentSignature: "1", creationDate: date, modificationDate: nil, location: nil,
            kind: .photo, isScreenshot: false, isFavorite: false, pixelWidth: 200, pixelHeight: 100, duration: .zero)
        return (record, try #require(context.makeImage()))
    }

    @available(macOS 26, iOS 26, visionOS 26, *) private func index(_ source: SharingSource) -> PhotoIndex {
        var config = PoolConfig.testing(directory: directory)
        config.photoLibrary = source
        config.people = InMemoryPeopleStore()
        config.makeEmbedding = { _ in ColorBackend() }
        config.downloader = CannedDownloader()
        config.places = FixedPlaceNames()
        config.textReader = FixedTextReader(text: nil)
        config.makeScreenshotLabeler = { _ in FixedCategoryLabeler() }
        config.makePhotoLabeler = { FixedCategoryLabeler() }
        return PhotoIndex(config: config)
    }

    private func failure(_ call: () async throws(PhotoIndexError) -> CGImage) async -> PhotoIndexError? {
        do { _ = try await call() } catch { return error }
        return nil
    }

    /// The colour at a point from the top left, as 0 or 1 per channel.
    private func color(of image: CGImage, x: Int, y: Int) throws -> [Int] {
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        try pixels.withUnsafeMutableBytes { bytes in
            let context = try #require(CGContext(
                data: bytes.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        let at = (y * image.width + x) * 4
        return pixels[at..<at + 3].map { $0 > 127 ? 1 : 0 }
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aFacesPictureIsASquareAroundItsBoxNeverEnlargedAndOnlyForSharedPhotos() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let (record, image) = try photo()
        let source = SharingSource(records: [record], images: ["photo": image])
        let photos = index(source)
        try await photos.index()

        // The box with 35 % room each side is 68 px; asked for 34, the photo loads at half size.
        let small = try await photos.image(of: face, fitting: CGSize(width: 34, height: 50))
        #expect((small.width, small.height) == (34, 34))
        #expect(try color(of: small, x: 17, y: 17) == [0, 0, 1])
        #expect(try color(of: small, x: 1, y: 1) == [1, 0, 0])
        let large = try await photos.image(of: face, fitting: CGSize(width: 500, height: 500))
        #expect((large.width, large.height) == (68, 68))

        let gone = await failure { () async throws(PhotoIndexError) in
            try await photos.image(of: PersonFace(photo: "gone", box: face.box), fitting: CGSize(width: 34, height: 34))
        }
        #expect(gone?.code == "picture.missing")
        #expect(await failure { () async throws(PhotoIndexError) in try await photos.image(of: face, fitting: .zero) }?.code == "picture.invalid_size")
        // A face at the corner is cut inside the photo: off centre, never black where the photo ends.
        let corner = try await photos.image(of: PersonFace(photo: "photo", box: FaceBox(x: 0, y: 0, width: 0.2, height: 0.4)), fitting: CGSize(width: 500, height: 500))
        #expect((corner.width, corner.height) == (68, 68))
        #expect(try color(of: corner, x: 0, y: 0) == [1, 0, 0])
        for box in [FaceBox(x: 0.5, y: 0.5, width: 0, height: 0.2), FaceBox(x: 0.9, y: 0, width: 0.2, height: 0.2), FaceBox(x: .nan, y: 0, width: 0.1, height: 0.1)] {
            let refused = await failure { () async throws(PhotoIndexError) in try await photos.image(of: PersonFace(photo: "photo", box: box), fitting: CGSize(width: 34, height: 34)) }
            #expect(refused?.code == "people.invalid")
        }
        source.share(.only([]))
        let unshared = await failure { () async throws(PhotoIndexError) in try await photos.image(of: face, fitting: CGSize(width: 34, height: 34)) }
        #expect(unshared?.code == "picture.missing")
    }
}
