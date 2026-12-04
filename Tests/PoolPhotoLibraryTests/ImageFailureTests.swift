import Foundation
import Photos
@testable import PoolPhotoLibrary
import PoolSources
import Testing

@Suite struct ImageFailureTests {
    typealias Source = PhotoKitImageLoader
    let offline = NSError(domain: PHPhotosError.errorDomain, code: PHPhotosError.Code.networkError.rawValue, userInfo: [NSLocalizedDescriptionKey: "The network is down."])
    let broken = NSError(domain: PHPhotosError.errorDomain, code: PHPhotosError.Code.invalidResource.rawValue, userInfo: [NSLocalizedDescriptionKey: "The resource is damaged."])

    @Test func aResultWithoutAnImageSaysWhy() {
        #expect(Source.failure(from: [PHImageCancelledKey: true, PHImageErrorKey: offline], network: true) == .cancelled)
        #expect(Source.failure(from: [PHImageResultIsInCloudKey: true], network: false) == .notOnDevice)
        #expect(Source.failure(from: [PHImageResultIsInCloudKey: true, PHImageErrorKey: broken], network: false) == .notOnDevice)
        #expect(Source.failure(from: nil, network: true) == .unreadable("Photos gave no image and no reason."))
    }

    @Test func aPhotoInICloudThatCouldNotBeDownloadedIsNotOnTheDevice() {
        let noInternet = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        let wrapped = NSError(domain: "CloudPhotoLibraryErrorDomain", code: 80, userInfo: [NSUnderlyingErrorKey: noInternet])
        let required = NSError(domain: PHPhotosError.errorDomain, code: PHPhotosError.Code.networkAccessRequired.rawValue)

        #expect(Source.failure(from: [PHImageResultIsInCloudKey: true, PHImageErrorKey: offline], network: true) == .notOnDevice)
        #expect(Source.failure(from: [PHImageResultIsInCloudKey: true], network: true) == .notOnDevice)
        #expect(Source.failure(from: [PHImageErrorKey: offline], network: true) == .notOnDevice)
        #expect(Source.failure(from: [PHImageErrorKey: required], network: true) == .notOnDevice)
        #expect(Source.failure(from: [PHImageErrorKey: wrapped], network: true) == .notOnDevice)
    }

    @Test func aPhotoPhotosCannotReadStaysUnreadable() {
        #expect(Source.failure(from: [PHImageErrorKey: broken], network: true)
            == .unreadable("Photos failed: The resource is damaged. (PHPhotosErrorDomain 3302)"))
        #expect(Source.failure(from: [PHImageResultIsInCloudKey: true, PHImageErrorKey: broken], network: true)
            == .unreadable("Photos failed while fetching it from iCloud: The resource is damaged. (PHPhotosErrorDomain 3302)"))
    }
}
