import Compression
import Foundation

/// Unpacks the place archive, a tar compressed with xz, in this process and as it streams: folders,
/// regular files and the pax headers before them. macOS's `._` companions hold only extended
/// attributes, which the system's tar applies rather than writes, so they are skipped.
enum PlaceArchive {
    enum Failure: Error, Sendable, Hashable {
        /// Not an xz stream of tar records, or one cut short.
        case damaged
        /// An entry that is not a folder or a regular file, or whose name leaves the folder.
        case rejected(String)
        case unwritable(String)
        case cancelled
    }

    private static let block = 512
    private static let chunk = 1 << 20

    static func unpack(_ archive: URL, into directory: URL) throws(Failure) {
        let input: FileHandle
        do { input = try FileHandle(forReadingFrom: archive) } catch { throw .damaged }
        defer { try? input.close() }
        let filter: InputFilter<Data>
        do {
            filter = try InputFilter(.decompress, using: .lzma, bufferCapacity: chunk) { try input.read(upToCount: $0) }
        } catch {
            throw .damaged
        }
        var stream = Stream(filter: filter)
        var extended = [String: String]()
        while true {
            if Task.isCancelled { throw .cancelled }
            let header = try stream.read(block)
            guard header.count == block else { throw .damaged }
            if header.allSatisfy({ $0 == 0 }) { return }
            guard let sum = octal(header[148..<156]), sum == checksum(header) else { throw .damaged }
            let name = extended["path"] ?? ustarName(header)
            guard let size = extended["size"].flatMap({ Int($0) }) ?? octal(header[124..<136]), (0..<(1 << 40)).contains(size) else { throw .damaged }
            extended = [:]
            let padded = (size + block - 1) / block * block
            switch header[156] {
            case UInt8(ascii: "x"):
                // A pax header is a few lines; a huge one would be held in memory whole.
                guard size <= chunk else { throw .damaged }
                extended = records(try stream.read(padded).prefix(size))
            case UInt8(ascii: "5"):
                try stream.skip(padded)
                let folder = try destination(name, in: directory, rootAllowed: true)
                do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) } catch { throw .unwritable(name) }
            case UInt8(ascii: "0"), 0:
                let file = try destination(name, in: directory)
                if file.lastPathComponent.hasPrefix("._") {
                    try stream.skip(padded)
                } else {
                    try write(&stream, size: size, to: file, name: name)
                    try stream.skip(padded - size)
                }
            default:
                throw .rejected(name)
            }
        }
    }

    private static func write(_ stream: inout Stream, size: Int, to file: URL, name: String) throws(Failure) {
        let fileManager = FileManager.default
        let output: FileHandle
        do {
            try fileManager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard fileManager.createFile(atPath: file.path, contents: nil) else { throw Failure.unwritable(name) }
            output = try FileHandle(forWritingTo: file)
        } catch {
            throw .unwritable(name)
        }
        defer { try? output.close() }
        var left = size
        while left > 0 {
            if Task.isCancelled { throw .cancelled }
            let data = try stream.read(min(left, chunk))
            guard !data.isEmpty else { throw .damaged }
            do { try output.write(contentsOf: data) } catch { throw .unwritable(name) }
            left -= data.count
        }
    }

    /// Where an entry goes; a name that is absolute or climbs out with `..` is refused. Only a folder
    /// may name the folder itself (`./`, as `tar -cJf … .` writes).
    private static func destination(_ name: String, in directory: URL, rootAllowed: Bool = false) throws(Failure) -> URL {
        let parts = name.split(separator: "/").filter { $0 != "." }
        guard !name.hasPrefix("/"), !parts.isEmpty || (rootAllowed && !name.isEmpty), !parts.contains("..") else { throw .rejected(name) }
        return parts.reduce(directory) { $0.appending(path: String($1)) }
    }

    private static func ustarName(_ header: Data) -> String {
        let name = text(header[0..<100])
        guard header[257..<262].elementsEqual("ustar".utf8) else { return name }
        let prefix = text(header[345..<500])
        return prefix.isEmpty ? name : prefix + "/" + name
    }

    private static func text(_ field: Data) -> String {
        String(decoding: field.prefix { $0 != 0 }, as: UTF8.self)
    }

    private static func octal(_ field: Data) -> Int? {
        let digits = text(field).trimmingCharacters(in: .whitespaces)
        return digits.isEmpty ? 0 : Int(digits, radix: 8)
    }

    /// The header's bytes added up, with its own checksum field counted as spaces.
    private static func checksum(_ header: Data) -> Int {
        header.indices.reduce(0) { $0 + ((148..<156).contains($1 - header.startIndex) ? 0x20 : Int(header[$1])) }
    }

    /// A pax header's `length key=value` lines. Values may be binary (extended attributes); only
    /// `path` and `size` are read, and as text.
    private static func records(_ data: Data) -> [String: String] {
        var result = [String: String]()
        var position = data.startIndex
        while position < data.endIndex {
            guard let space = data[position...].firstIndex(of: UInt8(ascii: " ")),
                  let length = Int(text(data[position..<space])), length > space - position + 1, length <= data.endIndex - position else { break }
            let record = data[data.index(after: space)..<(position + length - 1)]
            if let equals = record.firstIndex(of: UInt8(ascii: "=")) {
                result[text(record[..<equals])] = String(decoding: record[record.index(after: equals)...], as: UTF8.self)
            }
            position += length
        }
        return result
    }

    private struct Stream {
        let filter: InputFilter<Data>
        var buffered = Data()

        /// Up to `count` bytes; fewer only at the end of the stream.
        mutating func read(_ count: Int) throws(Failure) -> Data {
            while buffered.count < count {
                let more: Data?
                do { more = try filter.readData(ofLength: max(count - buffered.count, PlaceArchive.chunk)) } catch { throw .damaged }
                guard let more, !more.isEmpty else { break }
                buffered.append(more)
            }
            let taken = Data(buffered.prefix(count))
            buffered.removeFirst(taken.count)
            return taken
        }

        mutating func skip(_ count: Int) throws(Failure) {
            var left = count
            while left > 0 {
                let data = try read(min(left, PlaceArchive.chunk))
                guard !data.isEmpty else { throw .damaged }
                left -= data.count
            }
        }
    }
}
