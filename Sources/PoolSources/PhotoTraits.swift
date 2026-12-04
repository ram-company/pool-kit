import Foundation

/// How a photo or video was captured or made, as the camera and Photos record it.
public struct PhotoTraits: OptionSet, Sendable, Hashable, Codable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let live = PhotoTraits(rawValue: 1 << 0)
    public static let portrait = PhotoTraits(rawValue: 1 << 1)
    public static let panorama = PhotoTraits(rawValue: 1 << 2)
    public static let hdr = PhotoTraits(rawValue: 1 << 3)
    public static let burst = PhotoTraits(rawValue: 1 << 4)
    public static let sloMo = PhotoTraits(rawValue: 1 << 5)
    public static let timelapse = PhotoTraits(rawValue: 1 << 6)
    public static let cinematic = PhotoTraits(rawValue: 1 << 7)
    public static let spatial = PhotoTraits(rawValue: 1 << 8)
    public static let screenRecording = PhotoTraits(rawValue: 1 << 9)
    public static let edited = PhotoTraits(rawValue: 1 << 10)

    public static let names: [(String, PhotoTraits)] = [
        ("live", .live), ("portrait", .portrait), ("panorama", .panorama), ("hdr", .hdr), ("burst", .burst),
        ("slo-mo", .sloMo), ("timelapse", .timelapse), ("cinematic", .cinematic), ("spatial", .spatial),
        ("screen-recording", .screenRecording), ("edited", .edited),
    ]

    public var labels: [String] { Self.names.filter { contains($0.1) }.map(\.0) }
}
