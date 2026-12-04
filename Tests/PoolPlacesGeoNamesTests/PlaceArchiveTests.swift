import Compression
import Foundation
import PoolDownloadsTesting
import PoolPlaces
@testable import PoolPlacesGeoNames
import Testing

/// The place archive unpacks in this process: what it writes, what it skips and what it refuses.
@Suite struct PlaceArchiveTests {
    let folder = FileManager.default.temporaryDirectory.appending(path: "pool-place-archive-\(UUID().uuidString)")

    /// `tar --format pax -cJf` over NOTICE.txt (with an extended attribute) and outlines/names.tsv.
    static let packed = Data(base64Encoded: """
        /Td6WFoAAATm1rRGAgAhARYAAAB0L+Wj4DH/AmtdACgYSwSGSBse52ctcOi00znH9k93DHCj5Rc7O5m4QdDLEIFucscSgFE1t7rgFAXdzGaQIhjFEL3Do+T0PKNeDSFg3ViVXb+p08UJSG66RKJDnpxbQKGZAFWRqF25VGOachx4l59Rxq4o5Iy6/3eX9EB537Q//BtN0gZeSL6NhEYpfH3zTYDiEk61Ryv6Z7vai2saTO/DuML3x/16lUmHkCMGZnC1V8mSFL12svALX5idGeR9vsMk2FDHJVNFWFnM8V6UncrffPV+dH+W5+uTwEuKE611SNYjwiTVBCTsMFXhfwlFTQfZTRwUgjZG0JuBq0w7sz1ZZBZFPQMXu9cuT0v+XmrUAJS761BzcP5lbtmGQzRGxpZ4f7zwDHCX0jc0De8oEvMnbNOez7pggg1cA0w21XliohhJLe2PuNOEVwMkUwr3MqqhVJooJHEkn3mI431AwyG1d+lgU99Oetk47OqRkqALdZd4+m+WewwjdMXYx/Gl6Nj9moX+rOL/aI+qeGdti6+exPS6ChoMkpKQDsCTQcU0eFykrF9uBtEf8AGLYBLAlfvXs3ydlt4dEDSt1Is82MOHqE0oEoLqdQI750t2LS8hPgCmfBMwJQRE99qRNa4Ab+yrujKQNTo+p+H0eU2MNsywve0YwW2hTfxSS0rYO6bugxGw0MHvjQlANPsO1n2Z3Haf11L/f0JDVJlprVOOr/MC4m7ex7Xq3QWM/aPRDDsiXXSdO24qQsEjUcynOaGM0ynsQlQZ1qya3w482nEGgQGNRWNH5sxbycm3h5PzWMxxg8S2Q13FWbvhu7bT6JPlUtZyDWbZpgAAAO1Tc4cNfM9IAAGHBYBkAAAKqoeqscRn+wIAAAAABFla
        """, options: .ignoreUnknownCharacters)!

    /// `tar -cJf -s ',^,../,'` over escape.txt: entries named ../._escape.txt and ../escape.txt.
    static let climbing = Data(base64Encoded: """
        /Td6WFoAAATm1rRGAgAhARYAAAB0L+Wj4A//ATZdABdguFxjOTui8kv0HmmivNoGVEoknjk2azrWYvHvZf6TRxVcKrjhEvqjbw9bcVlTGbQYg4PiaqT3WI5YhifmR93+E9RQaLw6ol9ciG789M/pX2Lv4joVFPOr+xtpvUBUaHkz0jDmi26J/lLXBrTRaTnFq+xwFrqc7cHeleK9g/xYNM+F8RrTNyLP7DnMlk+QRBTKFRVx8ZCfiD8KNQYdwOElixnXi/cHXxc78Hf4Kr+nW915JucYkdjsrjv0+XTI2p6GkeTpY15GeKZXvnuHdJsmY7R7yl68GF45EosKWF72S5wWR5O5hZzXgb9tI+yDwy99ZwrmDEU4mQ+if9qlUNLgdE9uW+ffxk37LL8s+pynJ/vWCfaFQFoL8WFQ0ziRciAlpNGgpaHYsvlLNN+5Y6dn9z8DUAAAAABbeoxNn0fAZwAB0gKAIAAAQsp3M7HEZ/sCAAAAAARZWg==
        """, options: .ignoreUnknownCharacters)!

    private func archive(_ data: Data) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "\(UUID().uuidString).tar.xz")
        try data.write(to: file)
        return file
    }

    /// One tar entry with its header, for the entries the system's tar will not write.
    private static func entry(_ name: String, type: Character, body: Data = Data()) -> Data {
        var header = Data(count: 512)
        func put(_ text: String, at offset: Int) { header.replaceSubrange(offset..<(offset + text.utf8.count), with: Data(text.utf8)) }
        put(name, at: 0)
        put("0000644\0", at: 100)
        put(String(format: "%011o\0", body.count), at: 124)
        put("        ", at: 148)
        put(String(type), at: 156)
        put("ustar\u{0}00", at: 257)
        put(String(format: "%06o\0 ", header.reduce(0) { $0 + Int($1) }), at: 148)
        let padding = Data(count: (512 - body.count % 512) % 512)
        return header + body + padding
    }

    private static func xz(_ tar: Data) throws -> Data {
        var packed = Data()
        let filter = try OutputFilter(.compress, using: .lzma) { chunk in if let chunk { packed.append(chunk) } }
        try filter.write(tar + Data(count: 1024))
        try filter.finalize()
        return packed
    }

    @Test func itWritesFoldersAndFilesAndSkipsTheMacMetadata() async throws {
        let places = folder.appending(path: "Places")
        defer { try? FileManager.default.removeItem(at: folder) }
        try await Places.install(in: places, archive: try archive(Self.packed), downloader: CannedDownloader())
        #expect(try String(contentsOf: places.appending(path: "NOTICE.txt"), encoding: .utf8) == "notice\n")
        #expect(try String(contentsOf: places.appending(path: "outlines/names.tsv"), encoding: .utf8) == "a\tb\n")
        let written = try FileManager.default.subpathsOfDirectory(atPath: places.path).sorted()
        #expect(written == [".installed-\(Places.version)", "NOTICE.txt", "outlines", "outlines/names.tsv"])
    }

    @Test func itRefusesNamesThatLeaveTheFolderAndEntriesThatAreNotFiles() async throws {
        let places = folder.appending(path: "inside/Places")
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(throws: PlaceArchive.Failure.rejected("../._escape.txt")) { try PlaceArchive.unpack(try archive(Self.climbing), into: places) }
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "inside/escape.txt").path))
        await #expect(throws: PlacesError.downloadFailed("the archive could not be unpacked")) {
            try await Places.install(in: places, archive: try archive(Self.climbing), downloader: CannedDownloader())
        }
        #expect(!Places.isInstalled(in: places))

        let absolute = try archive(Self.xz(Self.entry("/tmp/escape.txt", type: "0", body: Data("x".utf8))))
        #expect(throws: PlaceArchive.Failure.rejected("/tmp/escape.txt")) { try PlaceArchive.unpack(absolute, into: places) }
        let link = try archive(Self.xz(Self.entry("NOTICE.txt", type: "2")))
        #expect(throws: PlaceArchive.Failure.rejected("NOTICE.txt")) { try PlaceArchive.unpack(link, into: places) }
    }

    @Test func aRootFolderEntryIsTheFolderAndAShortPaxLineIsIgnored() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let places = folder.appending(path: "Places")
        let tar = Self.entry("./", type: "5") + Self.entry("PaxHeader/NOTICE.txt", type: "x", body: Data("1 path=x\n".utf8))
            + Self.entry("./NOTICE.txt", type: "0", body: Data("notice\n".utf8))
        try PlaceArchive.unpack(try archive(Self.xz(tar)), into: places)
        #expect(try String(contentsOf: places.appending(path: "NOTICE.txt"), encoding: .utf8) == "notice\n")
        #expect(throws: PlaceArchive.Failure.rejected("./")) { try PlaceArchive.unpack(try archive(Self.xz(Self.entry("./", type: "0"))), into: places) }
    }

    @Test func aCutShortOrForeignArchiveIsDamaged() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let places = folder.appending(path: "Places")
        let built = try Self.xz(Self.entry("NOTICE.txt", type: "0", body: Data(repeating: 7, count: 5000)))
        #expect(throws: PlaceArchive.Failure.damaged) { try PlaceArchive.unpack(try archive(built.prefix(built.count / 2)), into: places) }
        #expect(throws: PlaceArchive.Failure.damaged) { try PlaceArchive.unpack(try archive(Data("not an archive".utf8)), into: places) }
        let hugeHeader = try Self.xz(Self.entry("PaxHeader/NOTICE.txt", type: "x", body: Data(count: (1 << 20) + 1)))
        #expect(throws: PlaceArchive.Failure.damaged) { try PlaceArchive.unpack(try archive(hugeHeader), into: places) }
    }
}
