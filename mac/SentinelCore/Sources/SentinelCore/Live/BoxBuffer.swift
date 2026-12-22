import Foundation

/// A single parsed ISO BMFF top-level box with its raw header and payload bytes intact.
public struct RawBox: Equatable, Sendable {
    public let type: String
    public let headerSize: Int
    public let totalSize: Int
    public let data: Data

    public var payload: Data { Data(data.dropFirst(headerSize)) }

    public init(type: String, headerSize: Int, totalSize: Int, data: Data) {
        self.type = type
        self.headerSize = headerSize
        self.totalSize = totalSize
        self.data = data
    }
}

/// Errors thrown while framing or demuxing fragmented MP4 (fMP4) byte streams.
public enum FMP4DemuxError: Error, Equatable, Sendable {
    case zeroSizeBox
    case invalidBoxSize(UInt64)
    case boxTooLarge(UInt64)
    case bufferOverflow(Int)
    case missingMdat
    case malformedBox(String)
    case unsupportedCodec(String)
}

/// Streaming ISO BMFF top-level box framer that handles arbitrary chunk splits,
/// extended 64-bit box sizes, size/buffer caps, and guarantees it never emits
/// a bare `moof` box without its matching `mdat`.
public struct BoxBuffer: Sendable {
    public static let defaultMaxBoxSize: Int = 64 * 1024 * 1024
    public static let defaultMaxBufferedBytes: Int = 64 * 1024 * 1024

    public let maxBoxSize: Int
    public let maxBufferedBytes: Int

    private var buffer = Data()

    public var bufferedCount: Int { buffer.count }

    public init(
        maxBoxSize: Int = BoxBuffer.defaultMaxBoxSize,
        maxBufferedBytes: Int = BoxBuffer.defaultMaxBufferedBytes
    ) {
        precondition(maxBoxSize >= 16, "maxBoxSize must fit an extended ISO BMFF header")
        precondition(maxBufferedBytes >= 0, "maxBufferedBytes must be non-negative")
        self.maxBoxSize = maxBoxSize
        self.maxBufferedBytes = maxBufferedBytes
    }

    public mutating func push(_ chunk: Data) throws -> [RawBox] {
        if !chunk.isEmpty {
            let (newCount, overflow) = buffer.count.addingReportingOverflow(chunk.count)
            guard !overflow else {
                throw FMP4DemuxError.bufferOverflow(Int.max)
            }
            _ = newCount
            buffer.append(chunk)
        }

        var emitted: [RawBox] = []
        let base = buffer.startIndex
        var cursor = 0
        let totalBuffered = buffer.count

        while cursor < totalBuffered {
            let remaining = totalBuffered - cursor
            guard remaining >= 8 else { break }

            let header = try parseHeader(in: buffer, offset: base + cursor, available: remaining)
            guard let header else { break }
            guard remaining >= header.totalSize else { break }

            let boxEnd = cursor + header.totalSize

            if header.type == "moof" {
                let afterMoof = totalBuffered - boxEnd
                guard afterMoof >= 8 else { break }

                let nextHeader = try parseHeader(in: buffer, offset: base + boxEnd, available: afterMoof)
                guard let nextHeader else { break }
                guard nextHeader.type == "mdat" else {
                    throw FMP4DemuxError.missingMdat
                }
                guard afterMoof >= nextHeader.totalSize else { break }

                let mdatEnd = boxEnd + nextHeader.totalSize
                let moofData = Data(buffer[(base + cursor)..<(base + boxEnd)])
                let mdatData = Data(buffer[(base + boxEnd)..<(base + mdatEnd)])

                emitted.append(RawBox(
                    type: header.type,
                    headerSize: header.headerSize,
                    totalSize: header.totalSize,
                    data: moofData
                ))
                emitted.append(RawBox(
                    type: nextHeader.type,
                    headerSize: nextHeader.headerSize,
                    totalSize: nextHeader.totalSize,
                    data: mdatData
                ))
                cursor = mdatEnd
            } else {
                let boxData = Data(buffer[(base + cursor)..<(base + boxEnd)])
                emitted.append(RawBox(
                    type: header.type,
                    headerSize: header.headerSize,
                    totalSize: header.totalSize,
                    data: boxData
                ))
                cursor = boxEnd
            }
        }

        if cursor > 0 {
            if cursor == totalBuffered {
                buffer.removeAll(keepingCapacity: true)
            } else {
                buffer = Data(buffer[(base + cursor)..<(base + totalBuffered)])
            }
        }

        if buffer.count > maxBufferedBytes {
            throw FMP4DemuxError.bufferOverflow(buffer.count)
        }

        return emitted
    }

    public mutating func reset() {
        buffer.removeAll(keepingCapacity: false)
    }

    private struct ParsedHeader {
        let type: String
        let headerSize: Int
        let totalSize: Int
    }

    private func parseHeader(in data: Data, offset: Int, available: Int) throws -> ParsedHeader? {
        guard available >= 8 else { return nil }

        let size32 = Self.readUInt32BE(data, at: offset)
        let type = String(decoding: data[(offset + 4)..<(offset + 8)], as: UTF8.self)

        if size32 == 0 {
            throw FMP4DemuxError.zeroSizeBox
        }

        let headerSize: Int
        let totalSize64: UInt64

        if size32 == 1 {
            guard available >= 16 else { return nil }
            let largeSize = Self.readUInt64BE(data, at: offset + 8)
            guard largeSize >= 16 else {
                throw FMP4DemuxError.invalidBoxSize(largeSize)
            }
            headerSize = 16
            totalSize64 = largeSize
        } else if size32 < 8 {
            throw FMP4DemuxError.invalidBoxSize(UInt64(size32))
        } else {
            headerSize = 8
            totalSize64 = UInt64(size32)
        }

        guard totalSize64 <= UInt64(maxBoxSize) else {
            throw FMP4DemuxError.boxTooLarge(totalSize64)
        }

        return ParsedHeader(type: type, headerSize: headerSize, totalSize: Int(totalSize64))
    }

    static func readUInt32BE(_ data: Data, at offset: Int) -> UInt32 {
        (UInt32(data[offset]) << 24)
            | (UInt32(data[offset + 1]) << 16)
            | (UInt32(data[offset + 2]) << 8)
            | UInt32(data[offset + 3])
    }

    static func readUInt64BE(_ data: Data, at offset: Int) -> UInt64 {
        (UInt64(readUInt32BE(data, at: offset)) << 32)
            | UInt64(readUInt32BE(data, at: offset + 4))
    }
}
