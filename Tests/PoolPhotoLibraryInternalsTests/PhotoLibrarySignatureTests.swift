import Foundation
import PoolPhotoLibraryInternals
import Testing

@Suite struct PhotoLibrarySignatureTests {
    @Test func aSignatureCarriesTheEditTime() {
        let edit = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(PhotoLibrarySignature.editDate(in: PhotoLibrarySignature.make(width: 10, height: 20, editDate: edit)) == edit)
        #expect(PhotoLibrarySignature.make(width: 10, height: 20, editDate: nil) == "10x20")
        #expect(PhotoLibrarySignature.editDate(in: "10x20") == nil)
    }
}
