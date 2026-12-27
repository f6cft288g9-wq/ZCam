import Foundation

/// Constants shared by the iPhone app, the Mac app and the tools.
enum ZCamConst {
    /// Bump when the control/media messages change incompatibly.
    static let protocolVersion = 1
    static let appVersion = "1.0.0"

    static let port: UInt16 = 47800
    static let bonjourType = "_zcam._tcp"

    /// Wire header magic "ZCAM".
    static let magic: UInt32 = 0x4D41_435A
    /// Wire framing version (header layout). Independent from `protocolVersion`.
    static let wireVersion: UInt16 = 1
    static let headerSize = 16
    static let maxPayload = 64 * 1024 * 1024

    static let heartbeatInterval: TimeInterval = 1.0
    /// Peer considered gone when nothing was received for this long.
    static let heartbeatTimeout: TimeInterval = 5.0
}

enum MsgType: UInt8 {
    case hello = 1
    case command = 2
    case ack = 3
    case status = 4
    case heartbeat = 5
    case event = 6
    case videoFormat = 10
    case videoFrame = 11
    case audioFrame = 13
}

struct WireMessage {
    let type: MsgType
    let flags: UInt8
    let payload: Data
}

enum WireFlags {
    static let keyframe: UInt8 = 0x01
}

/// Frames messages as: magic(4) wireVersion(2) type(1) flags(1) length(4) reserved(4) + payload.
enum WireCodec {
    static func encode(_ type: MsgType, flags: UInt8 = 0, payload: Data = Data()) -> Data {
        var w = ByteWriter(capacity: ZCamConst.headerSize + payload.count)
        w.u32(ZCamConst.magic)
        w.u16(ZCamConst.wireVersion)
        w.u8(type.rawValue)
        w.u8(flags)
        w.u32(UInt32(payload.count))
        w.u32(0)
        w.bytes(payload)
        return w.data
    }
}

/// Incremental decoder that handles partial reads and multiple messages per chunk.
final class WireDecoder {
    enum DecodeError: Error, LocalizedError {
        case badMagic
        case unsupportedWireVersion(UInt16)
        case payloadTooLarge(Int)

        var errorDescription: String? {
            switch self {
            case .badMagic: return "数据流格式错误（不是 Z录相机 的数据）"
            case .unsupportedWireVersion(let v): return "不支持的数据格式版本 \(v)"
            case .payloadTooLarge(let n): return "数据包过大（\(n) 字节）"
            }
        }
    }

    private var buffer = Data()
    private var readOffset = 0

    /// Bytes buffered but not yet consumed (for diagnostics).
    var bufferedBytes: Int { buffer.count - readOffset }

    func append(_ chunk: Data) throws -> [WireMessage] {
        if !chunk.isEmpty { buffer.append(chunk) }
        var messages: [WireMessage] = []

        while buffer.count - readOffset >= ZCamConst.headerSize {
            var header = ByteReader(buffer.subdata(in: (buffer.startIndex + readOffset)..<(buffer.startIndex + readOffset + ZCamConst.headerSize)))
            let magic = try header.u32()
            guard magic == ZCamConst.magic else { throw DecodeError.badMagic }
            let version = try header.u16()
            guard version == ZCamConst.wireVersion else { throw DecodeError.unsupportedWireVersion(version) }
            let rawType = try header.u8()
            let flags = try header.u8()
            let length = Int(try header.u32())
            guard length <= ZCamConst.maxPayload else { throw DecodeError.payloadTooLarge(length) }

            let total = ZCamConst.headerSize + length
            guard buffer.count - readOffset >= total else { break }

            let start = buffer.startIndex + readOffset + ZCamConst.headerSize
            let payload = buffer.subdata(in: start..<(start + length))
            readOffset += total

            // Unknown message types are skipped for forward compatibility.
            if let type = MsgType(rawValue: rawType) {
                messages.append(WireMessage(type: type, flags: flags, payload: payload))
            }
        }

        compactIfNeeded()
        return messages
    }

    private func compactIfNeeded() {
        if readOffset == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            readOffset = 0
        } else if readOffset > 4 * 1024 * 1024 && readOffset > buffer.count / 2 {
            buffer = buffer.subdata(in: (buffer.startIndex + readOffset)..<buffer.endIndex)
            readOffset = 0
        }
    }
}
