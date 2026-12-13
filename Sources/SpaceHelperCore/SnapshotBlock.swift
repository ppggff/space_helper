import Compression
import Darwin
import Foundation

/// Blocks are independent. The high bit of the stored length marks compression.
enum SnapshotBlock {
    static let byteLimit = 256 * 1024
    static let compressedFlag: UInt32 = 1 << 31
    static func algorithm(for column: BinaryColumn) -> compression_algorithm {
        column == .names ? COMPRESSION_LZFSE : COMPRESSION_BROTLI
    }

    static func transform(
        _ source: UnsafeRawBufferPointer, into destination: UnsafeMutableRawBufferPointer,
        column: BinaryColumn, decode: Bool
    ) {
        switch column.stride {
        case 1: destination.copyMemory(from: source)
        case 4: transform(source, into: destination, as: UInt32.self, delta: column.usesBlockDeltas, decode: decode)
        case 8: transform(source, into: destination, as: UInt64.self, delta: column.usesBlockDeltas, decode: decode)
        default: preconditionFailure("Unexpected snapshot column stride")
        }
    }

    /// Byte planes improve compression of both small integers and deltas. The
    /// first delta in a block is relative to zero so blocks can be read alone.
    private static func transform<Word: FixedWidthInteger>(
        _ source: UnsafeRawBufferPointer, into destination: UnsafeMutableRawBufferPointer,
        as _: Word.Type, delta: Bool, decode: Bool
    ) {
        let width = MemoryLayout<Word>.stride
        let count = source.count / width
        if decode {
            var previous: Word = 0
            for row in 0..<count {
                var word: Word = 0
                for byte in 0..<width {
                    word |= Word(source[byte * count + row]) << (byte * 8)
                }
                let difference = (word >> 1) ^ (0 &- (word & 1))
                let value = delta ? previous &+ difference : word
                destination.storeBytes(of: value, toByteOffset: row * width, as: Word.self)
                previous = value
            }
        } else {
            var previous: Word = 0
            for row in 0..<count {
                let value = source.loadUnaligned(fromByteOffset: row * width, as: Word.self)
                let difference = value &- previous
                let sign = 0 &- (difference >> (Word.bitWidth - 1))
                let word = delta ? (difference << 1) ^ sign : value
                for byte in 0..<width {
                    destination[byte * count + row] = UInt8(truncatingIfNeeded: word >> (byte * 8))
                }
                previous = value
            }
        }
    }
}

final class SnapshotBlockEncoder {
    private let transformed = UnsafeMutablePointer<UInt8>.allocate(capacity: SnapshotBlock.byteLimit)
    private let encoded = UnsafeMutablePointer<UInt8>.allocate(capacity: SnapshotBlock.byteLimit)
    private let previousBytes = UnsafeMutablePointer<UInt8>.allocate(capacity: SnapshotBlock.byteLimit)
    private let scratch: UnsafeMutableRawPointer
    private var previousColumn: BinaryColumn?
    private var previousCount = 0
    private var previousEncodedCount = 0

    init() {
        let lzfse = compression_encode_scratch_buffer_size(COMPRESSION_LZFSE)
        let brotli = compression_encode_scratch_buffer_size(COMPRESSION_BROTLI)
        scratch = .allocate(byteCount: max(1, lzfse, brotli), alignment: 64)
    }

    deinit {
        transformed.deallocate()
        encoded.deallocate()
        previousBytes.deallocate()
        scratch.deallocate()
    }

    func encode(
        _ bytes: UnsafeRawBufferPointer, column: BinaryColumn,
        _ write: (UInt32, UnsafeRawBufferPointer) throws -> Void
    ) rethrows {
        let count = bytes.count
        precondition(count > 0 && count <= SnapshotBlock.byteLimit && count.isMultiple(of: column.stride))
        if previousEncodedCount > 0, previousColumn == column, previousCount == count,
           memcmp(bytes.baseAddress!, previousBytes, count) == 0 {
            try write(UInt32(previousEncodedCount) | SnapshotBlock.compressedFlag, .init(start: encoded, count: previousEncodedCount))
            return
        }
        previousEncodedCount = 0
        let source: UnsafePointer<UInt8>
        if !column.usesBytePlanes {
            source = bytes.baseAddress!.assumingMemoryBound(to: UInt8.self)
        } else {
            SnapshotBlock.transform(bytes, into: .init(start: transformed, count: count), column: column, decode: false)
            source = UnsafePointer(transformed)
        }
        let size = compression_encode_buffer(encoded, count, source, count, scratch, SnapshotBlock.algorithm(for: column))
        if size > 0, size < count {
            // Constant or sparse columns can have long runs of identical blocks
            // even after deletions shift the output block boundaries.
            if column != .names, size <= 256 {
                memcpy(previousBytes, bytes.baseAddress!, count)
                previousColumn = column
                previousCount = count
                previousEncodedCount = size
            }
            try write(UInt32(size) | SnapshotBlock.compressedFlag, .init(start: encoded, count: size))
        } else {
            try write(UInt32(count), bytes)
        }
    }
}

struct SnapshotBlockLocation {
    let offset: Int
    let storedBytes: Int
    let decodedBytes: Int
    let compressed: Bool
    // First byte-identical full block in this column, or the block itself.
    let cacheIndex: Int

    func validate(from address: UnsafeRawPointer, column: BinaryColumn, using buffer: UnsafeMutableRawBufferPointer) throws {
        guard compressed else { return }
        let source = (address + offset).assumingMemoryBound(to: UInt8.self)
        let count = compression_decode_buffer(buffer.baseAddress!.assumingMemoryBound(to: UInt8.self), decodedBytes + 1,
                                             source, storedBytes, nil, SnapshotBlock.algorithm(for: column))
        guard count == decodedBytes else {
            throw BinaryFormatError.invalid("Snapshot block could not be decompressed")
        }
    }

    func decodeNames(from address: UnsafeRawPointer, to destination: UnsafeMutablePointer<UInt8>) -> Bool {
        let source = (address + offset).assumingMemoryBound(to: UInt8.self)
        if compressed {
            return compression_decode_buffer(destination, decodedBytes, source, storedBytes, nil,
                                             SnapshotBlock.algorithm(for: .names)) == decodedBytes
        }
        destination.initialize(from: source, count: decodedBytes)
        return true
    }

    func decode(from address: UnsafeRawPointer, column: BinaryColumn) throws -> Data {
        let source = address.advanced(by: offset).assumingMemoryBound(to: UInt8.self)
        guard compressed else { return Data(bytes: source, count: decodedBytes) }
        var data = Data(count: decodedBytes)
        let actualCount = data.withUnsafeMutableBytes {
            compression_decode_buffer($0.baseAddress!.assumingMemoryBound(to: UInt8.self), decodedBytes,
                                      source, storedBytes, nil, SnapshotBlock.algorithm(for: column))
        }
        guard actualCount == decodedBytes else {
            throw BinaryFormatError.invalid("Snapshot block could not be decompressed")
        }
        if !column.usesBytePlanes { return data }
        return data.withUnsafeBytes { bytes in
            var result = Data(count: decodedBytes)
            result.withUnsafeMutableBytes {
                SnapshotBlock.transform(bytes, into: $0, column: column, decode: true)
            }
            return result
        }
    }
}
