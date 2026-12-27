import Foundation

// MARK: - Media payloads (binary)

/// HEVC stream description, sent before every keyframe.
struct VideoFormatPayload: Equatable {
    static let codecHEVC: UInt32 = 0x6876_6331 // 'hvc1'
    static let color709: UInt8 = 1

    var codec: UInt32 = VideoFormatPayload.codecHEVC
    var width: Int
    var height: Int
    var fps: Int
    var colorTag: UInt8 = VideoFormatPayload.color709
    var parameterSets: [Data]

    func encoded() -> Data {
        var w = ByteWriter(capacity: 64 + parameterSets.reduce(0) { $0 + $1.count + 4 })
        w.u32(codec)
        w.u32(UInt32(width))
        w.u32(UInt32(height))
        w.u32(UInt32(fps))
        w.u8(colorTag)
        w.u8(UInt8(parameterSets.count))
        for ps in parameterSets { w.lengthPrefixed(ps) }
        return w.data
    }

    static func decode(_ data: Data) throws -> VideoFormatPayload {
        var r = ByteReader(data)
        let codec = try r.u32()
        let width = Int(try r.u32())
        let height = Int(try r.u32())
        let fps = Int(try r.u32())
        let colorTag = try r.u8()
        let count = Int(try r.u8())
        var sets: [Data] = []
        for _ in 0..<count { sets.append(try r.lengthPrefixed()) }
        return VideoFormatPayload(codec: codec, width: width, height: height, fps: fps, colorTag: colorTag, parameterSets: sets)
    }
}

/// One encoded HEVC access unit (length-prefixed NAL units, 4-byte lengths).
struct VideoFramePayload {
    var ptsNanos: Int64
    var frameIndex: UInt64
    var data: Data

    func encoded() -> Data {
        var w = ByteWriter(capacity: 16 + data.count)
        w.i64(ptsNanos)
        w.u64(frameIndex)
        w.bytes(data)
        return w.data
    }

    static func decode(_ data: Data) throws -> VideoFramePayload {
        var r = ByteReader(data)
        let pts = try r.i64()
        let index = try r.u64()
        return VideoFramePayload(ptsNanos: pts, frameIndex: index, data: r.rest())
    }
}

/// Signed 16-bit little-endian interleaved PCM.
struct AudioFramePayload {
    var ptsNanos: Int64
    var sampleRate: UInt32
    var channels: UInt8
    var frameCount: UInt32
    var pcm: Data

    func encoded() -> Data {
        var w = ByteWriter(capacity: 24 + pcm.count)
        w.i64(ptsNanos)
        w.u32(sampleRate)
        w.u8(channels)
        w.u32(frameCount)
        w.bytes(pcm)
        return w.data
    }

    static func decode(_ data: Data) throws -> AudioFramePayload {
        var r = ByteReader(data)
        let pts = try r.i64()
        let rate = try r.u32()
        let ch = try r.u8()
        let frames = try r.u32()
        let pcm = r.rest()
        guard ch > 0, pcm.count == Int(frames) * Int(ch) * 2 else { throw ByteReader.ReadError.outOfBounds }
        return AudioFramePayload(ptsNanos: pts, sampleRate: rate, channels: ch, frameCount: frames, pcm: pcm)
    }
}

// MARK: - JSON helpers

enum JSONIO {
    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return e
    }()

    static func encode<T: Encodable>(_ value: T) -> Data {
        (try? encoder.encode(value)) ?? Data("{}".utf8)
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try JSONDecoder().decode(type, from: data)
    }
}
