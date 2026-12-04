import Foundation
@_spi(PoolCLI) import PoolFaces
@_spi(PoolCLI) import PoolIndex
@_spi(PoolCLI) import PoolIndexSQLite
@_spi(PoolCLI) import PoolPlaces
@_spi(PoolCLI) import PoolSearch
@_spi(PoolCLI) import PoolSources
import Testing

@Suite struct KeepOnlyTests {
    let store: PhotoStore

    init() throws {
        store = try PhotoStore(url: temporaryURL("keep-only"), signature: "test")
    }

    @Test func photosLeftOutGoWithEverythingReadFromThemAndOtherSourcesStay() throws {
        _ = try store.sync([record("kept", source: "photos"), record("gone", source: "photos")], source: "photos")
        _ = try store.sync([record("/f/1.jpg", source: "folder:/f")], source: "folder:/f")
        let rows = try store.rowIDs()
        let gone = try #require(rows["gone"])
        try store.saveEmbeddings(rows.values.map { ($0, [1, 0]) }, failures: [])
        try store.saveText([(gone, "boarding pass")])
        let face = FoundFace(
            box: FaceBox(x: 0.1, y: 0.1, width: 0.2, height: 0.2), pixels: 40, quality: nil, roll: nil, yaw: nil, pitch: nil,
            sharpness: nil, eyeOpenness: nil, vector: nil)
        try store.saveFaces([(gone, [face])], source: "faces", revision: "1")
        let tbilisi = Places.Place(
            id: 611_717, name: "Tbilisi", names: ["Tbilisi"], region: "Tbilisi", countryCode: "GE", country: "Georgia",
            population: 1_049_498, coordinate: Coordinate(latitude: 41.69411, longitude: 44.83368))
        try store.savePlaces([(gone, tbilisi)])
        try store.syncAlbums(
            [
                PhotoAlbum(id: "trip", title: "Trip", kind: .album, photoIDs: ["gone"]),
                PhotoAlbum(id: "both", title: "Both", kind: .album, photoIDs: ["kept", "gone"]),
                PhotoAlbum(id: "empty", title: "To Sort", kind: .album, photoIDs: []),
            ],
            source: "photos", keepingPeople: false)
        var there = PhotoQuery()
        there.places = ["Tbilisi"]
        #expect(try store.settled(there).places == ["Tbilisi"])
        #expect(try store.faceProgress().faces == 1)

        #expect(try store.keepOnly(["kept"], source: "photos") == 1)

        #expect(try store.photoIDs(source: "photos") == ["kept"])
        #expect(try store.photoIDs(source: "folder:/f") == ["/f/1.jpg"])
        #expect(try store.vectorCount(signature: "test") == 2)
        #expect(try store.wordRanks(for: ["boarding"], limit: 10).isEmpty)
        #expect(try store.faceProgress().faces == 0)
        #expect(try store.albums().map { "\($0.title):\($0.count)" }.sorted() == ["Both:1", "To Sort:0"])
        #expect(throws: IndexError.self) { try store.settled(there) }
        #expect(try store.keepOnly(["kept"], source: "photos") == 0)
    }

    @Test func removingThePhotoThatJoinedAnEventSplitsIt() throws {
        let hour = 3_600.0
        let photos = [("9am", 9.0), ("11am", 11.0), ("1pm", 13.0)].map { record($0.0, source: "photos", date: Date(timeIntervalSince1970: $0.1 * hour)) }
        _ = try store.sync(photos, source: "photos")
        try store.rebuildEvents()
        let events = { () throws -> [String: Int64] in
            Dictionary(uniqueKeysWithValues: try store.records(ids: ["9am", "11am", "1pm"]).compactMap { record in record.event.map { (record.id, $0) } })
        }
        #expect(Set(try events().values).count == 1)

        #expect(try store.keepOnly(["9am", "1pm"], source: "photos") == 1)
        let after = try events()
        #expect(after.count == 2)
        #expect(after["9am"] != after["1pm"])
    }
}
