import CoreGraphics
import Foundation
@_spi(PoolCLI) import PoolFaceGrouping
import PoolFacesTesting
@_spi(PoolCLI) import PoolIndexTesting
@_spi(PoolCLI) @testable import PoolKit
import PoolSourcesTesting
import Synchronization
import Testing

/// The time limit turns a job that never ends into a failure, not a hang.
@Suite(.timeLimit(.minutes(1))) struct PeopleTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "poolkit-people-\(UUID().uuidString)")

    /// Sixteen photos, each with one face: the first eight of one person, the rest of another. Each image has
    /// its own width, which is how the reader tells them apart.
    @available(macOS 26, iOS 26, visionOS 26, *)
    private func config(library: ([PhotoRecord], [String: CGImage]) -> any AssetSource = { InMemoryAssetSource(records: $0, images: $1) }) throws -> PoolConfig {
        var config = try writerConfig(directory: directory, count: 0, backend: SlowBackend(delay: .zero, batches: .init()))
        var images = [String: CGImage](), vectors = [Int: [Float]](), faces = MadeUpFaces()
        let records = try (0..<16).map { n in
            let width = 16 + n
            let context = try #require(CGContext(
                data: nil, width: width, height: 12, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
            ))
            images["photo-\(n)"] = try #require(context.makeImage())
            vectors[width] = faces.face(of: n < 8 ? 1 : 2)
            return PhotoRecord(
                id: "photo-\(n)", source: "memory", contentSignature: "1", creationDate: Date(timeIntervalSince1970: Double(n)),
                modificationDate: nil, location: nil, kind: .photo, isScreenshot: false, isFavorite: false, pixelWidth: width, pixelHeight: 12, duration: .zero,
            )
        }
        config.photoLibrary = library(records, images)
        let reader = FixedFaceReader { [vectors] image in
            vectors[image.width].map { values in
                [FoundFace(
                    box: FaceBox(x: 0.25, y: 0.25, width: 0.5, height: 0.5), pixels: 200, quality: 0.9, roll: 0, yaw: 0, pitch: 0, sharpness: nil,
                    eyeOpenness: nil, vector: FaceVector(source: "made-up", revision: "1", confidence: nil, values: values))]
            }
        }
        config.faces = FaceSetup(source: "made-up", makeReader: { reader }) { _ in
            PoolFaceGrouper(options: FaceGrouping.Options(link: 0.85, minimumNeighbours: 3, accept: 0.6, merge: 0.85))
        }
        return config
    }

    private func photos(of names: Set<String>) -> PhotoQuery {
        var query = PhotoQuery()
        query.people = names
        query.sort = .newest
        query.limit = 100
        return query
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func facesReadAreGroupedIntoPeopleTheAppNamesAndSearchesBy() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = try config()
        let index = PhotoIndex(config: config)
        try await index.index(options: config.indexOptions, origin: .backgroundWake)
        #expect(try await index.people().isEmpty)

        let summary = try await index.readFaces()
        #expect(summary.read == 16 && summary.faces == 16 && summary.groups == 2)
        let groups = try await index.people()
        #expect(groups.map(\.photoCount) == [8, 8] && groups.allSatisfy { $0.name == nil })

        try await index.name(groups[0], as: "Maya")
        let people = try await index.people()
        let maya = try #require(people.first)
        #expect(maya.name == "Maya" && maya.photoCount == 8 && people.count == 2)
        #expect(try await index.faces(of: maya).count == 8)

        let found = try await index.search(photos(of: ["Maya"]))
        #expect(Set(found.matches.map(\.photo.id)) == Set(try await index.faces(of: maya).map(\.photo)))
        #expect(found.matches.count == 8)
    }

    /// A search text reads the people's names as they are now: one named, renamed or merged since the last call included.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aSearchTextReadsEachNameAsItIsNow() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = PhotoIndex(config: try config())
        _ = try await index.readFaces()
        func people(in text: String) async throws -> [String] {
            try await index.interpret(text).candidates.compactMap { if case .person(let id) = $0.payload { id } else { nil } }
        }
        #expect(try await people(in: "Maya at the beach").isEmpty)
        let groups = try await index.people()
        try await index.name(groups[0], as: "Maya")
        let maya = try #require(try await index.people().first { $0.name == "Maya" })
        #expect(try await people(in: "Maya at the beach") == [maya.id])
        #expect(try await people(in: "Maya at the beach") == [maya.id])
        try await index.name(maya, as: "Mia")
        #expect(try await people(in: "Maya at the beach").isEmpty)
        #expect(try await people(in: "Mia at the beach") == [maya.id])
    }

    /// An app that only reads faces never runs `prepare()` or `index()`: it gets every photo's faces and its people without the search model.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func facesAreReadWithoutIndexingOrLoadingTheSearchModel() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var config = try config()
        let batches = SlowBackend.Batches()
        config.makeEmbedding = { _ in SlowBackend(delay: .zero, batches: batches) }
        let index = PhotoIndex(config: config)
        let summary = try await index.readFaces()
        #expect(summary.read == 16 && summary.faces == 16 && summary.groups == 2)
        #expect(batches.loads == 0)
        let groups = try await index.people()
        #expect(groups.map(\.photoCount) == [8, 8])
        #expect(try await index.search(photos(of: [groups[0].id])).matches.count == 8)
        #expect(batches.loads == 0)
        // A second call lists the library again and finds nothing left to read.
        #expect(try await index.readFaces().read == 0)
    }

    /// `remoteWorkers = 0` fetches nothing from iCloud: neither a face call nor the faces after a pass asks for the network.
    @Test(arguments: [false, true]) @available(macOS 26, iOS 26, visionOS 26, *)
    func anAppThatFetchesNothingFromICloudReadsFacesOnlyFromTheDevice(afterAPass: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let asked = Mutex<[Bool]>([])
        // Half the photos are only in iCloud.
        var config = try config { records, images in
            NetworkRecordingSource(base: InMemoryAssetSource(records: records, images: images), onDeviceOnly: { id in
                (Int(id.split(separator: "-").last ?? "") ?? 0) % 2 == 0
            }) { network in asked.withLock { $0.append(network) } }
        }
        config.indexOptions.remoteWorkers = 0
        config.resumesUnfinishedWork = false
        let index = PhotoIndex(config: config)
        if afterAPass { try await index.index() } else { try await index.readFaces() }
        #expect(!asked.withLock { $0 }.isEmpty)
        #expect(asked.withLock { $0 }.allSatisfy { $0 == false })
        #expect(index.unfinished.isEmpty)
    }

    /// An app that only reads faces works with a config whose search model cannot even be made.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func facesAreReadWhenTheSearchModelCannotBeMade() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var config = try config()
        config.makeEmbedding = { _ throws(ModelError) in throw .notInstalled("no model on this device") }
        let summary = try await PhotoIndex(config: config).readFaces()
        #expect(summary.read == 16 && summary.groups == 2)
    }

    /// Each step of a face run has a value an app can show, grouping included, which said nothing before.
    @MainActor @Test @available(macOS 26, iOS 26, visionOS 26, *) func facesSaysEachStepOfARunAndEndsWithItsSummary() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = PhotoIndex(config: try config())
        #expect(index.faces == .notStarted)
        let heard = Mutex<[FaceStatus]>([])
        // Told on the main thread, so registering again in the handler follows every change.
        @Sendable func follow() {
            let status = withObservationTracking { index.faces } onChange: { follow() }
            heard.withLock { $0.append(status) }
        }
        follow()
        let summary = try await index.readFaces()
        await mainThreadCaughtUp()
        // Steps stored before the main thread gets to them are told together, so only the order and the end are certain.
        let steps = heard.withLock { $0 }
        #expect(steps.first == .notStarted && steps.last == .done(summary) && index.faces == .done(summary))
        #expect(!steps.dropFirst().contains(.notStarted))
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aFaceRunThatFailsSaysSo() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var broken = try config()
        broken.faces = FaceSetup(source: "made-up", makeReader: { () throws(FaceModelError) -> any FaceReading in throw .unreadable("gone") }) { _ in
            PoolFaceGrouper(options: FaceGrouping.Options(link: 0.85, minimumNeighbours: 3, accept: 0.6, merge: 0.85))
        }
        let index = PhotoIndex(config: broken)
        await #expect(throws: PhotoIndexError.self) { try await index.readFaces() }
        guard case .failed(let error) = index.faces else { Issue.record("faces \(index.faces)"); return }
        #expect(error.code == "faces.unreadable")
    }

    /// Faces come with indexing, in the same run: an app that sets a face model calls index() and has its people.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func indexReadsFacesInTheSamePass() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = PhotoIndex(config: try config())
        let summary = try await index.index()
        #expect(summary.embedded == 16)
        #expect(try await index.people().map(\.photoCount) == [8, 8])
        guard case .done(let faces) = index.faces else { Issue.record("faces \(index.faces)"); return }
        #expect(faces.read == 16 && faces.groups == 2)
        #expect(!index.unfinished.contains { $0.kind == .faces })
        #expect(try await index.readFaces().read == 0)
    }

    /// The face model is often downloaded after the first index: the faces are owed, not a failure, and read once it is there.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aFaceModelNotInstalledLeavesTheFacesOwed() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var config = try config()
        let installed = Mutex(false)
        config.faces?.isInstalled = { installed.withLock { $0 } }
        config.resumesUnfinishedWork = false
        let index = PhotoIndex(config: config)
        #expect(try await index.index().embedded == 16)
        #expect(index.unfinished.contains { $0.kind == .faces } && index.faces == .notStarted)
        installed.withLock { $0 = true }
        try await index.index()
        #expect(!index.unfinished.contains { $0.kind == .faces })
        #expect(try await index.people().count == 2)
    }

    /// An adapter whose model cannot load yet says so in `faces`; the pass ends well and the faces stay owed.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aFaceModelThatCannotLoadLeavesTheFacesOwed() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var config = try config()
        config.faces?.makeReader = { () throws(FaceModelError) -> any FaceReading in throw .unreadable("gone") }
        config.resumesUnfinishedWork = false
        let index = PhotoIndex(config: config)
        #expect(try await index.index().paused == nil)
        guard case .failed(let error) = index.faces else { Issue.record("faces \(index.faces)"); return }
        #expect(error.code == "faces.unreadable")
        #expect(try await index.progress().embedded == 16)
        #expect(index.unfinished.contains { $0.kind == .faces })
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aBackgroundWakeReadsNoFaces() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = try config()
        let index = PhotoIndex(config: config)
        #expect(try await index.index(options: config.indexOptions, origin: .backgroundWake).embedded == 16)
        let people = try await index.people()
        #expect(index.faces == .notStarted && people.isEmpty)
    }

    /// The power setting holds faces as it holds embedding: they stay owed and the next run reads them.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func thePowerSettingHoldsTheFaceStage() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var config = try config()
        let facesStarted = Mutex(false)
        config.faces?.isInstalled = { facesStarted.withLock { $0 = true }; return true }
        config.power = .custom { _ in facesStarted.withLock { $0 } ? .pause : .run }
        // No scheduler: nothing goes on by itself, and resumeUnfinished is called below.
        config.resumesUnfinishedWork = true
        let index = PhotoIndex(config: config)
        let summary = try await index.index()
        #expect(summary.embedded == 16 && summary.paused == .byApp)
        guard case .paused(.byApp, read: 0, of: 16) = index.faces else { Issue.record("faces \(index.faces)"); return }
        #expect(index.unfinished.contains { $0.kind == .faces })
        // Going on with the work left follows the power setting too.
        #expect(await index.resumeUnfinished(time: .wrapUp) == .paused)
        guard case .paused = index.faces else { Issue.record("faces \(index.faces)"); return }
        #expect(index.unfinished.contains { $0.kind == .faces })
    }

    /// The app's own face call stops for the power setting too, with the faces read so far kept and the rest owed.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func thePowerSettingHoldsTheAppsFaceCall() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var config = try config()
        let hot = Mutex(false)
        config.power = .custom { _ in hot.withLock { $0 } ? .pause : .run }
        config.resumesUnfinishedWork = false
        let index = PhotoIndex(config: config)
        try await index.index(options: config.indexOptions, origin: .backgroundWake)
        hot.withLock { $0 = true }
        let summary = try await index.readFaces()
        #expect(summary.read == 0 && summary.paused == .byApp)
        #expect(index.unfinished.contains { $0.kind == .faces })
        hot.withLock { $0 = false }
        #expect(try await index.readFaces().read == 16)
    }

    /// A pass that finds every photo's faces read does not load the face model again.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aPassWithNoFacesToReadLeavesTheModelUnloaded() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var config = try config()
        let loads = Mutex(0)
        let makeReader = try #require(config.faces?.makeReader)
        config.faces?.makeReader = { () throws(FaceModelError) -> any FaceReading in
            loads.withLock { $0 += 1 }
            return try makeReader()
        }
        let index = PhotoIndex(config: config)
        try await index.index()
        try await index.index()
        #expect(loads.withLock { $0 } == 1)
        guard case .done(let faces) = index.faces else { Issue.record("faces \(index.faces)"); return }
        #expect(faces.read == 0 && faces.groups == 2)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aGroupNobodyNamedIsSearchedByItsIdUntilItIsNamed() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = PhotoIndex(config: try config())
        try await index.index()
        try await index.readFaces()
        let group = try #require(try await index.people().first)
        #expect(group.name == nil && group.id.hasPrefix("g"))

        let found = try await index.search(photos(of: [group.id]))
        #expect(Set(found.matches.map(\.photo.id)) == Set(try await index.faces(of: group).map(\.photo)))
        #expect(found.matches.count == 8)

        // Named, the group goes by the person's id and name: its own id has gone, like one a regroup dropped.
        try await index.name(group, as: "Maya")
        for gone in [group.id, "g999"] {
            do throws(PhotoIndexError) {
                _ = try await index.search(photos(of: [gone]))
                Issue.record("searched \(gone)")
            } catch {
                #expect(error.code == "people.unknown_person")
            }
        }
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aGroupsIdWinsOverAPersonNamedLikeIt() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = PhotoIndex(config: try config())
        try await index.index()
        try await index.readFaces()
        let groups = try await index.people()
        let unnamed = groups[0]
        try await index.name(groups[1], as: unnamed.id.uppercased())
        let row = try #require(try await index.people().first { $0.id == unnamed.id })

        let found = try await index.search(photos(of: [unnamed.id]))
        #expect(Set(found.matches.map(\.photo.id)) == Set(try await index.faces(of: row).map(\.photo)))
        let named = try await index.search(photos(of: [unnamed.id.uppercased()]))
        #expect(Set(named.matches.map(\.photo.id)).isDisjoint(with: found.matches.map(\.photo.id)))
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func anEditMadeFromPeopleReadBeforeAnotherEditIsRefused() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = PhotoIndex(config: try config())
        try await index.index()
        try await index.readFaces()
        let groups = try await index.people()
        try await index.name(groups[0], as: "Maya")
        await #expect(throws: PhotoIndexError.self) { try await index.name(groups[1], as: "Lee") }
        try await index.name(try await index.people()[1], as: "Lee")
        #expect(Set(try await index.people().compactMap(\.name)) == ["Maya", "Lee"])
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func facesSavedByARunStoppedBeforeGroupingAreGroupedByTheNextRun() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = try config()
        let index = PhotoIndex(config: config)
        try await index.index(options: config.indexOptions, origin: .backgroundWake)
        // What a run cut before grouping leaves: every photo read for faces, and no groups.
        let store = try config.openIndex(config.model.signature, config.people, .writing)
        let rows = try store.pendingFaces(PhotoQuery(), source: "made-up", revision: "1", after: nil, limit: 100)
        let reader = try #require(config.faces).makeReader()
        var read = [(rowID: Int64, faces: [FoundFace])]()
        for row in rows {
            let image = try #require(await config.photoLibrary?.jobImage(for: row.record, side: 1200))
            read.append((row.rowID, try await reader.faces(in: image)))
        }
        try store.saveFaces(read, source: "made-up", revision: "1")
        #expect(try await index.people().isEmpty)

        let summary = try await index.readFaces()
        #expect(summary.read == 0 && summary.groups == 2)
        #expect(try await index.people().count == 2)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func faceReadingLeftUnfinishedGoesOnAtTheNextOpening() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var config = try config()
        config.resumesUnfinishedWork = true
        try await PhotoIndex(config: config).index()
        WorkIntents(directory: directory).begin(UnfinishedWork(kind: .faces, scope: PhotoQuery(), started: .now))

        let reopened = PhotoIndex(config: config)
        await Resumption.task(for: reopened)?.value
        #expect(try await reopened.people().count == 2)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func faceReadingLeftUnfinishedIsDroppedWithoutAFaceSetup() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var config = try config()
        config.faces = nil
        config.resumesUnfinishedWork = true
        try await PhotoIndex(config: config).index()
        WorkIntents(directory: directory).begin(UnfinishedWork(kind: .faces, scope: PhotoQuery(), started: .now))

        let reopened = PhotoIndex(config: config)
        await Resumption.task(for: reopened)?.value
        #expect(reopened.unfinished.isEmpty)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func withoutAFaceSetupPeopleAndSearchingByPersonAreRefused() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var config = try config()
        config.faces = nil
        let index = PhotoIndex(config: config)
        try await index.index()
        await #expect(throws: PhotoIndexError.self) { try await index.readFaces() }
        await #expect(throws: PhotoIndexError.self) { try await index.search(photos(of: ["Maya"])) }
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aFaceRejectedFromAGroupNobodyNamedLeavesItAtOnceAndForGood() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = PhotoIndex(config: try config())
        try await index.readFaces()
        let group = try #require(try await index.people().first)
        #expect(group.name == nil && group.photoCount == 8)
        let face = try #require(try await index.faces(of: group).last)

        try await index.reject(face, from: group)
        let after = try await index.people()
        #expect(after.map(\.photoCount).sorted() == [7, 8])
        let smaller = try #require(after.first { $0.photoCount == 7 })
        #expect(!(try await index.faces(of: smaller)).contains(face))
        // The summary read before the reject no longer matches what the group is.
        await #expect { try await index.reject(face, from: group) } throws: { ($0 as? PhotoIndexError)?.code == "people.changed" }

        // Grouping again, as the next read does, keeps the face out.
        try await index.readFaces()
        let regrouped = try await index.people()
        #expect(regrouped.map(\.photoCount).sorted() == [7, 8])
        let group7 = try #require(regrouped.first { $0.photoCount == 7 })
        #expect(!(try await index.faces(of: group7)).contains(face))
        // A second face rejected from the same group leaves too, although it was among the first reject's other faces.
        let second = try #require(try await index.faces(of: group7).last)
        try await index.reject(second, from: group7)
        let twice = try await index.people()
        let group6 = try #require(twice.first { $0.photoCount == 6 })
        let left = try await index.faces(of: group6)
        #expect(!left.contains(second) && !left.contains(face))
        try await index.name(group6, as: "Maya")
        #expect(try await index.search(photos(of: ["Maya"])).matches.count == 6)
    }

    /// A reject whose grouping fails records nothing: the group and the people file stay as they were, and it can be asked again.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aRejectWhoseGroupingFailsRecordsNothing() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        final class Switch: Sendable { let fails = Mutex(false) }
        struct Switchable: FaceGrouper {
            let base: any FaceGrouper
            let switched: Switch
            var signature: String { base.signature }
            func groups(of faces: FacesToGroup, respecting said: FaceLabels) throws(FaceModelError) -> [[Int64]] {
                if switched.fails.withLock({ $0 }) { throw .unreadable("the grouper exited") }
                return try base.groups(of: faces, respecting: said)
            }
        }
        let switched = Switch()
        var config = try config()
        let base = try #require(config.faces)
        config.faces = FaceSetup(source: "made-up", makeReader: base.makeReader) { source in
            Switchable(base: base.makeGrouper(source), switched: switched)
        }
        let index = PhotoIndex(config: config)
        try await index.readFaces()
        let group = try #require(try await index.people().first)
        let face = try #require(try await index.faces(of: group).last)
        let decisions = try config.people.load().decisions.count

        switched.fails.withLock { $0 = true }
        await #expect(throws: PhotoIndexError.self) { try await index.reject(face, from: group) }
        #expect(try config.people.load().decisions.count == decisions)
        #expect(try await index.people().map(\.photoCount) == [8, 8])

        switched.fails.withLock { $0 = false }
        try await index.reject(face, from: try #require(try await index.people().first { $0.id == group.id }))
        #expect(try await index.people().map(\.photoCount).sorted() == [7, 8])
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func someoneOnlyPhotosNamesCanBeRenamedAndCorrected() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        // Photos names the first person in all eight of their photos, at the centre of the face.
        let named = (0..<8).map { NamedFace(person: "photos-ana", name: "Ana", isOwner: false, photo: "photo-\($0)", x: 0.5, y: 0.5) }
        let index = PhotoIndex(config: try config { NamingSource(base: InMemoryAssetSource(records: $0, images: $1), named: named) })
        try await index.index()
        try await index.readFaces()
        let ana = try #require(try await index.people().first { $0.name == "Ana" })
        #expect(ana.photoCount == 8)
        let face = try #require(try await index.faces(of: ana).last)
        try await index.reject(face, from: ana)
        let after = try #require(try await index.people().first { $0.name == "Ana" })
        #expect(after.photoCount == 7)
        try await index.name(after, as: "Anna")
        #expect(try await index.people().first?.name == "Anna")
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func peopleLeaveOutPhotosThePersonStoppedSharingAndAFaceThatLeftCannotBeCorrected() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let sharing = Mutex<SharingSource?>(nil)
        let config = try config { records, images in
            let source = SharingSource(id: "memory", records: records, images: images)
            sharing.withLock { $0 = source }
            return source
        }
        let index = PhotoIndex(config: config)
        try await index.index()
        try await index.readFaces()
        try await index.name(try await index.people()[0], as: "Maya")
        let maya = try #require(try await index.people().first)
        let faces = try await index.faces(of: maya)
        let first = try #require(faces.first)
        let source = try #require(sharing.withLock { $0 })
        let kept = Set((0..<16).map { "photo-\($0)" }).subtracting([first.photo])
        source.share(.only(kept))

        let now = try #require(try await index.people().first { $0.name == "Maya" })
        #expect(now.photoCount == 7)
        #expect(try await index.faces(of: now).contains { $0.photo == first.photo } == false)
        let decisions = try config.people.load().decisions.count
        await #expect(throws: PhotoIndexError.self) { try await index.reject(first, from: now) }
        #expect(try config.people.load().decisions.count == decisions)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aNameFromPhotosLeftBehindByARenameIsFreeAgain() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let named = (0..<8).map { NamedFace(person: "photos-ana", name: "Ana", isOwner: false, photo: "photo-\($0)", x: 0.5, y: 0.5) }
        let index = PhotoIndex(config: try config { NamingSource(base: InMemoryAssetSource(records: $0, images: $1), named: named) })
        try await index.index()
        try await index.readFaces()
        try await index.name(try #require(try await index.people().first { $0.name == "Ana" }), as: "Anna")
        let other = try #require(try await index.people().first { $0.name == nil })
        try await index.name(other, as: "Ana")
        #expect(Set(try await index.people().compactMap(\.name)) == ["Anna", "Ana"])
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func anEditOfSomeonePhotosNoLongerNamesIsRefused() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let named = (0..<8).map { NamedFace(person: "photos-ana", name: "Ana", isOwner: false, photo: "photo-\($0)", x: 0.5, y: 0.5) }
        let naming = Mutex<NamingSource?>(nil)
        let config = try config { records, images in
            let source = NamingSource(base: InMemoryAssetSource(records: records, images: images), named: named)
            naming.withLock { $0 = source }
            return source
        }
        let index = PhotoIndex(config: config)
        try await index.index()
        try await index.readFaces()
        let ana = try #require(try await index.people().first { $0.name == "Ana" })
        try #require(naming.withLock { $0 }).names.withLock { $0 = [] }
        try await index.index()
        #expect(try await index.people().contains { $0.name == "Ana" } == false)
        await #expect(throws: PhotoIndexError.self) { try await index.name(ana, as: "Anna") }
        #expect(try config.people.load().people.isEmpty)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aSearchTextNamingSomeoneIsReadAsThatPersonOnceTheConfigHasFaces() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = PhotoIndex(config: try config())
        try await index.index()
        try await index.readFaces()
        try await index.name(try await index.people()[0], as: "Maya")
        let maya = try #require(try await index.people().first { $0.name == "Maya" })
        let read = try await index.interpret("Maya at the beach")
        let person = try #require(read.candidates.first { if case .person = $0.payload { true } else { false } })
        #expect(person.payload == .person(maya.id))
        #expect(person.reason != .notSearchable)
        #expect(try await index.search(read.query(accepting: [person.id])).matches.count == maya.photoCount)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aFacePassNotesItsWorkUntilItEndsWell() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var broken = try config()
        broken.faces = FaceSetup(source: "made-up", makeReader: { () throws(FaceModelError) -> any FaceReading in throw .unreadable("gone") }) { _ in
            PoolFaceGrouper.tuned(for: "made-up")
        }
        try await PhotoIndex(config: broken).index(options: broken.indexOptions, origin: .backgroundWake)
        await #expect(throws: PhotoIndexError.self) { try await PhotoIndex(config: broken).readFaces() }
        let noted = try #require(PhotoIndex(config: broken).unfinished.first { $0.kind == .faces })
        #expect(noted.scope == PhotoQuery())
        try await PhotoIndex(config: try config()).readFaces()
        #expect(PhotoIndex(config: broken).unfinished.contains { $0.kind == .faces } == false)
    }

    /// The photos, of the sixteen, whose faces and whose text the index holds as read.
    @available(macOS 26, iOS 26, visionOS 26, *)
    private func read(_ index: PhotoIndex) throws -> (faces: Set<Int>, text: Set<Int>) {
        let store = try index.config.openIndex(index.config.model.signature, index.config.people, .writing)
        // Sixteen photos fit one page.
        let unreadFaces = try store.pendingFaces(PhotoQuery(), source: "made-up", revision: "1", after: nil, limit: 64)
        let unreadText = try store.pendingTextNewestFirst(PhotoQuery(), after: nil, limit: 64)
        func numbers(_ rows: [(rowID: Int64, record: PhotoRecord, cursor: PendingCursor)]) -> Set<Int> {
            Set(0..<16).subtracting(rows.compactMap { Int($0.record.id.dropFirst("photo-".count)) })
        }
        return (numbers(unreadFaces), numbers(unreadText))
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func theNewestPhotosFacesAreReadWithTheirTextAndALargerCountReadsOnlyThoseItAdds() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var config = try config()
        config.textReader = FixedTextReader { image in "sign \(image.width)" }
        let index = PhotoIndex(config: config)
        #expect(try await index.readFaces(newest: 4).read == 4)
        // Once the app reads text, the face job reads it too, only from the photos it reads.
        #expect(try await index.readText(newest: 1).read == 1)
        #expect(try await index.readFaces(newest: 6).read == 2)
        let first = try read(index)
        #expect(first.faces == [10, 11, 12, 13, 14, 15] && first.text == [10, 11, 15])
        // A smaller count reads nothing; one inside dates counts the newest of those dates.
        #expect(try await index.readFaces(newest: 3).read == 0)
        var range = PhotoQuery()
        range.to = Date(timeIntervalSince1970: 8)
        #expect(try await index.readFaces(in: range, newest: 2).read == 2)
        let second = try read(index)
        #expect(second.faces == [6, 7, 10, 11, 12, 13, 14, 15] && second.text == [6, 7, 10, 11, 15])
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aFaceCountIsNotedUntilTheJobEndsWellAndACountBelowOneIsRefused() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var broken = try config()
        broken.faces = FaceSetup(source: "made-up", makeReader: { () throws(FaceModelError) -> any FaceReading in throw .unreadable("gone") }) { _ in
            PoolFaceGrouper.tuned(for: "made-up")
        }
        await #expect(throws: PhotoIndexError.self) { try await PhotoIndex(config: broken).readFaces(newest: 3) }
        let noted = try #require(PhotoIndex(config: broken).unfinished.first { $0.kind == .faces })
        #expect(noted.scope == PhotoQuery() && noted.newest == 3)
        // The next opening goes on with the same count.
        var config = try config()
        config.resumesUnfinishedWork = true
        let index = PhotoIndex(config: config)
        await Resumption.task(for: index)?.value
        #expect(try read(index).faces == [13, 14, 15])
        #expect(index.unfinished.isEmpty)
        await #expect { try await index.readFaces(newest: 0) } throws: { ($0 as? PhotoIndexError)?.code == "search.invalid_query" }
        var faceless = config
        faceless.faces = nil
        await #expect { try await PhotoIndex(config: faceless).readFaces(newest: 0) } throws: { ($0 as? PhotoIndexError)?.code == "search.invalid_query" }
    }

    @Test func anAppBuildsPeopleAndFacesForItsOwnTests() {
        let face = PersonFace(photo: "photo-1", box: FaceBox(x: 0.1, y: 0.2, width: 0.3, height: 0.3))
        let maya = PersonSummary(id: "p1", name: "Maya", photoCount: 3, faceCount: 4, cover: face)
        let group = PersonSummary(id: "g2", name: nil, photoCount: 2, faceCount: 2, cover: nil)
        #expect(maya.name == "Maya" && maya.cover == face && group.name == nil)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aNameTwoPeopleShareIsNotReadAsEitherOfThem() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        // Photos names both people Maya: each is someone of their own.
        let named = (0..<16).map { NamedFace(person: $0 < 8 ? "maya-one" : "maya-two", name: "Maya", isOwner: false, photo: "photo-\($0)", x: 0.5, y: 0.5) }
        let index = PhotoIndex(config: try config { NamingSource(base: InMemoryAssetSource(records: $0, images: $1), named: named) })
        try await index.index()
        try await index.readFaces()
        #expect(try await index.people().filter { $0.name == "Maya" }.count == 2)
        let read = try await index.interpret("photos with Maya")
        #expect(read.candidates.contains { if case .person = $0.payload { true } else { false } } == false)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aRefusedFaceQueryLeavesTheUnfinishedPassAlone() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var broken = try config()
        broken.faces = FaceSetup(source: "made-up", makeReader: { () throws(FaceModelError) -> any FaceReading in throw .unreadable("gone") }) { _ in
            PoolFaceGrouper.tuned(for: "made-up")
        }
        let index = PhotoIndex(config: broken)
        try await index.index(options: broken.indexOptions, origin: .backgroundWake)
        await #expect(throws: PhotoIndexError.self) { try await index.readFaces() }
        var byPerson = PhotoQuery()
        byPerson.people = ["Maya"]
        await #expect(throws: PhotoIndexError.self) { try await index.readFaces(in: byPerson) }
        #expect(index.unfinished.first { $0.kind == .faces }?.scope == PhotoQuery())
        // A name the index still lacks once the library is listed is refused as well.
        var album = PhotoQuery()
        album.albums = ["No such album"]
        await #expect { try await index.readFaces(in: album) } throws: { ($0 as? PhotoIndexError)?.code == "index.unknown_name" }
        #expect(index.unfinished.first { $0.kind == .faces }?.scope == PhotoQuery())
        // A library that refuses is found before the entry is written again.
        let owed = index.unfinished
        var denied = broken
        denied.photoLibrary = InMemoryAssetSource(failure: .access(.denied))
        await #expect { try await PhotoIndex(config: denied).readFaces() } throws: { ($0 as? PhotoIndexError)?.code == "source.access_denied" }
        #expect(index.unfinished == owed)
    }

    /// The index may still hold a name the library has dropped: the call is refused once the listing says so, and by
    /// then it must not have replaced the unfinished job.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aFaceQueryRefusedOnlyAfterTheListingLeavesTheUnfinishedJobAlone() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var library: AlbumSource?
        var broken = try config { records, images in
            let source = AlbumSource(
                base: InMemoryAssetSource(records: records, images: images), albums: [PhotoAlbum(id: "trip", title: "Trip", kind: .album, photoIDs: ["photo-0"])])
            library = source
            return source
        }
        broken.faces = FaceSetup(source: "made-up", makeReader: { () throws(FaceModelError) -> any FaceReading in throw .unreadable("gone") }) { _ in
            PoolFaceGrouper.tuned(for: "made-up")
        }
        let index = PhotoIndex(config: broken)
        try await index.index(options: broken.indexOptions, origin: .backgroundWake)
        await #expect(throws: PhotoIndexError.self) { try await index.readFaces(newest: 3) }
        let owed = index.unfinished
        #expect(owed.first { $0.kind == .faces }?.newest == 3)
        try #require(library).albumList.withLock { $0 = [] }
        var trip = PhotoQuery()
        trip.albums = ["Trip"]
        await #expect { try await index.readFaces(in: trip) } throws: { ($0 as? PhotoIndexError)?.code == "index.unknown_name" }
        #expect(index.unfinished == owed)
    }

    /// The face job over the library leaves screenshots out, so it does not cover a call that asks for them. One entry
    /// is kept for a kind: the later call's.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aFaceJobOverScreenshotsIsNotedThoughOneOverTheLibraryIsUnfinished() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var broken = try config()
        broken.faces = FaceSetup(source: "made-up", makeReader: { () throws(FaceModelError) -> any FaceReading in throw .unreadable("gone") }) { _ in
            PoolFaceGrouper.tuned(for: "made-up")
        }
        let index = PhotoIndex(config: broken)
        try await index.index(options: broken.indexOptions, origin: .backgroundWake)
        await #expect(throws: PhotoIndexError.self) { try await index.readFaces() }
        var screenshots = PhotoQuery()
        screenshots.kinds = [.screenshot]
        await #expect(throws: PhotoIndexError.self) { try await index.readFaces(in: screenshots) }
        #expect(index.unfinished.first { $0.kind == .faces }?.scope == screenshots)
    }

    /// `indexOptions.readsFaces = false` lets `index()` finish embedding without reading faces, while `readFaces()` still works later.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func readsFacesOffSkipsFacesInIndexUntilReadFacesIsCalled() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var cfg = try config()
        cfg.indexOptions.readsFaces = false
        cfg.resumesUnfinishedWork = false
        let index = PhotoIndex(config: cfg)

        let indexed = try await index.index()
        #expect(indexed.embedded == 16)
        #expect(index.faces == .notStarted)
        #expect(try await index.people().isEmpty)
        #expect(index.unfinished.isEmpty)

        let summary = try await index.readFaces()
        #expect(summary.read == 16 && summary.faces == 16 && summary.groups == 2)
        #expect(try await index.people().count == 2)
    }

    /// `person(containing:)` follows a face across naming and across regrouping that changes unnamed group ids.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func personContainingFollowsAFaceAcrossNamingAndRegrouping() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = PhotoIndex(config: try config())
        _ = try await index.readFaces()

        let groups = try await index.people()
        #expect(groups.count == 2)
        let firstGroup = groups[0]
        let firstCover = try #require(firstGroup.cover)

        // Matches the exact face and a slightly shifted box in the same photo.
        let foundUnnamed = try #require(try await index.person(containing: firstCover))
        #expect(foundUnnamed.id == firstGroup.id && foundUnnamed.name == nil)
        let shifted = PersonFace(
            photo: firstCover.photo,
            box: FaceBox(x: firstCover.box.x + 0.02, y: firstCover.box.y + 0.02, width: firstCover.box.width, height: firstCover.box.height))
        #expect(try await index.person(containing: shifted)?.id == firstGroup.id)

        // Naming retires the unnamed `g...` id; `person(containing:)` follows the same face to the named person.
        try await index.name(firstGroup, as: "Maya")
        let foundNamed = try #require(try await index.person(containing: firstCover))
        #expect(foundNamed.name == "Maya" && foundNamed.id != firstGroup.id)
        #expect(try await index.search(photos(of: [foundNamed.id])).matches.count == 8)

        // Rejecting a face from the second unnamed group regroups and returns a fresh summary for a remaining face.
        let secondGroup = try #require(try await index.people().first { $0.name == nil })
        let secondFaces = try await index.faces(of: secondGroup)
        let kept = secondFaces[0]
        let rejected = secondFaces[1]
        try await index.reject(rejected, from: secondGroup)
        let afterReject = try #require(try await index.person(containing: kept))
        #expect(afterReject.name == nil && afterReject.photoCount == 7)
        #expect(try await index.person(containing: rejected) == nil)
        // The returned summary carries the current revision and faces, so edits against it succeed.
        try await index.name(afterReject, as: "Leo")
        #expect(try await index.person(containing: kept)?.name == "Leo")

        // Unknown photo / unknown box returns nil.
        let missing = PersonFace(photo: "photo-999", box: FaceBox(x: 0.1, y: 0.1, width: 0.2, height: 0.2))
        #expect(try await index.person(containing: missing) == nil)
    }

    /// Without `config.faces`, `person(containing:)` throws `not_supported`.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func personContainingWithoutFacesThrowsNotSupported() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var cfg = try config()
        cfg.faces = nil
        let index = PhotoIndex(config: cfg)
        let face = PersonFace(photo: "photo-0", box: FaceBox(x: 0.25, y: 0.25, width: 0.5, height: 0.5))
        await #expect { try await index.person(containing: face) } throws: { ($0 as? PhotoIndexError)?.code == "not_supported" }
    }
}

/// A source whose albums the test changes between listings.
private final class AlbumSource: AssetSource {
    let base: InMemoryAssetSource
    let albumList: Mutex<[PhotoAlbum]>

    init(base: InMemoryAssetSource, albums: [PhotoAlbum]) {
        self.base = base
        albumList = Mutex(albums)
    }

    var id: String { base.id }
    func requireAccess() throws(SourceError) { try base.requireAccess() }
    func assets() async throws(SourceError) -> [PhotoRecord] { try await base.assets() }
    func albums() async throws(SourceError) -> [PhotoAlbum] { albumList.withLock { $0 } }
    func image(for asset: PhotoRecord, longSide: CGFloat) async throws(ImageFailure) -> CGImage { try await base.image(for: asset, longSide: longSide) }
}

/// A source that also names people in its photos, as Photos does; its names may change between passes.
private final class NamingSource: AssetSource {
    let base: InMemoryAssetSource
    let names: Mutex<[NamedFace]>

    init(base: InMemoryAssetSource, named: [NamedFace]) {
        self.base = base
        names = Mutex(named)
    }

    var id: String { base.id }
    func requireAccess() throws(SourceError) { try base.requireAccess() }
    func assets() async throws(SourceError) -> [PhotoRecord] { try await base.assets() }
    func namedFaces() async throws(SourceError) -> [NamedFace]? { names.withLock { $0 } }
    func image(for asset: PhotoRecord, longSide: CGFloat) async throws(ImageFailure) -> CGImage { try await base.image(for: asset, longSide: longSide) }
}
