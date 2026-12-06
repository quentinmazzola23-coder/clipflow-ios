import CoreMedia
import Foundation

private struct MediaTimeValue: Codable {
    let value: Int64
    let scale: Int32
    let flags: UInt32
    let epoch: Int64
    init(_ t: CMTime) { value = t.value; scale = t.timescale; flags = t.flags.rawValue; epoch = t.epoch }
    var time: CMTime { CMTime(value: value, timescale: scale, flags: CMTimeFlags(rawValue: flags), epoch: epoch) }
}
private struct MediaRangeValue: Codable { let start: MediaTimeValue; let duration: MediaTimeValue }

@propertyWrapper
struct StoredTime: Codable, Equatable, Sendable {
    var wrappedValue: CMTime
    init(wrappedValue: CMTime) { self.wrappedValue = wrappedValue }
    init(from decoder: Decoder) throws { wrappedValue = try MediaTimeValue(from: decoder).time }
    func encode(to encoder: Encoder) throws { try MediaTimeValue(wrappedValue).encode(to: encoder) }
}

@propertyWrapper
struct StoredTimeRange: Codable, Equatable, Sendable {
    var wrappedValue: CMTimeRange
    init(wrappedValue: CMTimeRange) { self.wrappedValue = wrappedValue }
    init(from decoder: Decoder) throws {
        let saved = try MediaRangeValue(from: decoder)
        wrappedValue = CMTimeRange(start: saved.start.time, duration: saved.duration.time)
    }
    func encode(to encoder: Encoder) throws {
        try MediaRangeValue(start: MediaTimeValue(wrappedValue.start), duration: MediaTimeValue(wrappedValue.duration)).encode(to: encoder)
    }
}
