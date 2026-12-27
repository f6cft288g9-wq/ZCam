import Foundation

/// Little-endian binary writer used by the wire protocol.
struct ByteWriter {
    private(set) var data = Data()

    init(capacity: Int = 64) {
        data.reserveCapacity(capacity)
    }

    mutating func u8(_ v: UInt8) { data.append(v) }
    mutating func u16(_ v: UInt16) { appendInteger(v) }
    mutating func u32(_ v: UInt32) { appendInteger(v) }
    mutating func u64(_ v: UInt64) { appendInteger(v) }
    mutating func i32(_ v: Int32) { appendInteger(v) }
    mutating func i64(_ v: Int64) { appendInteger(v) }
    mutating func f64(_ v: Double) { appendInteger(v.bitPattern) }
    mutating func bytes(_ d: Data) { data.append(d) }

    mutating func lengthPrefixed(_ d: Data) {
        u32(UInt32(d.count))
        data.append(d)
    }

    private mutating func appendInteger<T: FixedWidthInteger>(_ v: T) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
}

/// Little-endian binary reader with bounds checking (never traps on malformed input).
struct ByteReader {
    enum ReadError: Error { case outOfBounds }

    let data: Data
    private(set) var offset: Int

    init(_ data: Data) {
        self.data = data
        self.offset = data.startIndex
    }

    var remaining: Int { data.endIndex - offset }

    mutating func u8() throws -> UInt8 {
        guard remaining >= 1 else { throw ReadError.outOfBounds }
        let v = data[offset]
        offset += 1
        return v
    }

    mutating func u16() throws -> UInt16 { try readInteger() }
    mutating func u32() throws -> UInt32 { try readInteger() }
    mutating func u64() throws -> UInt64 { try readInteger() }
    mutating func i32() throws -> Int32 { try readInteger() }
    mutating func i64() throws -> Int64 { try readInteger() }
    mutating func f64() throws -> Double { Double(bitPattern: try readInteger()) }

    mutating func bytes(_ count: Int) throws -> Data {
        guard count >= 0, remaining >= count else { throw ReadError.outOfBounds }
        let d = data.subdata(in: offset..<(offset + count))
        offset += count
        return d
    }

    mutating func lengthPrefixed() throws -> Data {
        let n = Int(try u32())
        return try bytes(n)
    }

    mutating func rest() -> Data {
        let d = data.subdata(in: offset..<data.endIndex)
        offset = data.endIndex
        return d
    }

    private mutating func readInteger<T: FixedWidthInteger>() throws -> T {
        let size = MemoryLayout<T>.size
        guard remaining >= size else { throw ReadError.outOfBounds }
        var v: T = 0
        _ = withUnsafeMutableBytes(of: &v) { dst in
            data.copyBytes(to: dst, from: offset..<(offset + size))
        }
        offset += size
        return T(littleEndian: v)
    }
}
