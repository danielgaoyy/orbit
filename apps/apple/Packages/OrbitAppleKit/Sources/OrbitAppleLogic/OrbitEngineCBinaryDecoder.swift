import Foundation

// MARK: - Scoped-Borrow Zero-JSON Binary Page & OVDL v1 Decoder (Swift 6 Strict Concurrency)

public enum OrbitCBinaryDecodeError: Error, Equatable, Sendable {
    case bufferTooSmall
    case invalidMagic(UInt32)
    case unsupportedAbiMajor(UInt16)
    case invalidRecordStride(UInt16)
    case outOfBoundsSpan(offset: UInt32, length: UInt32, pageByteLen: UInt32)
    case invalidUtf8
    case malformedTlv
    case malformedVectorDisplayList
}

/// Decoded 32-byte `OrbitPageHeaderC` (`ORB3` ABI v3).
public struct OrbitCBinaryPageHeader: Equatable, Sendable {
    public static let expectedMagic: UInt32 = 0x3342_524F
    public static let supportedAbiMajor: UInt16 = 3
    public static let minimumRecordStride: UInt16 = 64

    public let magic: UInt32
    public let abiMajor: UInt16
    public let abiMinor: UInt16
    public let recordStride: UInt16
    public let streamKind: UInt8
    public let pageFlags: UInt8
    public let pageByteLen: UInt32
    public let recordCount: UInt32
    public let recordsOffset: UInt32
    public let payloadOffset: UInt32
    public let pageGen: UInt32

    public var isJumboPage: Bool { (pageFlags & 0x01) != 0 }
    public var isResyncSnapshot: Bool { (pageFlags & 0x02) != 0 }
}

public struct OrbitCBinaryPromptBadge: Equatable, Sendable {
    public let kind: String
    public let label: String
    public let path: String?
}

public struct OrbitCBinaryExternalBlobRef: Equatable, Sendable {
    public let blobId: UInt64
    public let primaryLen: UInt32
    public let auxLen: UInt32
}

/// Value-copied decoded projection of a 64-byte `OrbitRecordHeaderC` + its variable payload.
/// Follows RFC §3.2 Scoped-Borrow Transit: all spans are copied into compact Swift value types
/// inside `orbit_channel_drain_pages` before the backing 64 KiB slab page returns to Rust's pool.
public struct OrbitCBinaryRecord: Equatable, Sendable {
    public let seq: UInt64
    public let timestampMs: Int64
    public let epoch: UInt32
    public let contentRev: UInt32
    public let hostSlot: UInt16
    public let hostGen: UInt16
    public let agentHandle: UInt32
    public let turnSlot: UInt32
    public let recordKind: UInt16
    public let auxCodec: UInt16
    public let flags: UInt32
    public let metricA: UInt32
    public let primaryUtf8: String
    public let rawAuxUtf8: String?
    public let auxTlvBytes: [UInt8]
    public let externalBlobRef: OrbitCBinaryExternalBlobRef?

    public var agentGen: UInt8 {
        UInt8((agentHandle >> 24) & 0xFF)
    }

    public var agentSlot: UInt32 {
        agentHandle & 0x00FF_FFFF
    }

    public var isStreaming: Bool {
        (flags & 0x01) != 0
    }

    public var isThinkingDelta: Bool {
        (flags & 0x02) != 0
    }
}

// MARK: - Decoded OVDL v1 (`OrbitVectorDisplayList`) Value Types

public enum OrbitDecodedVectorOp: UInt16, Equatable, Sendable {
    case fillRect = 1
    case strokeRect = 2
    case drawLine = 3
    case fillPath = 4
    case strokePath = 5
    case drawTextRun = 6
    case pushClipRect = 7
    case popClip = 8
}

public enum OrbitDecodedPathSegOp: UInt32, Equatable, Sendable {
    case moveTo = 1
    case lineTo = 2
    case quadTo = 3
    case cubicTo = 4
    case close = 5
}

public struct OrbitDecodedVectorCmd: Equatable, Sendable {
    public let op: OrbitDecodedVectorOp
    public let flags: UInt16
    /// Packed `0xRRGGBBAA` sRGB color.
    public let rgba: UInt32
    public let x: Float
    public let y: Float
    public let w: Float
    public let h: Float
    public let paramA: Float
    public let auxOffset: UInt32
    public let auxCount: UInt32
}

public struct OrbitDecodedPathSeg: Equatable, Sendable {
    public let op: OrbitDecodedPathSegOp
    public let p0: Float
    public let p1: Float
    public let p2: Float
    public let p3: Float
    public let p4: Float
    public let p5: Float
}

public struct OrbitDecodedVectorDisplayList: Equatable, Sendable {
    public static let expectedMagic: UInt32 = 0x4C44_564F // "OVDL" little-endian
    public static let expectedVersion: UInt32 = 1

    public let widthPt: Float
    public let heightPt: Float
    public let baselinePt: Float
    public let commands: [OrbitDecodedVectorCmd]
    public let segments: [OrbitDecodedPathSeg]
    public let utf8Pool: [UInt8]

    public func text(for cmd: OrbitDecodedVectorCmd) -> String? {
        guard cmd.op == .drawTextRun else { return nil }
        let start = Int(cmd.auxOffset)
        let len = Int(cmd.auxCount)
        guard start >= 0, len >= 0, start <= utf8Pool.count - len else { return nil }
        return String(decoding: utf8Pool[start..<(start + len)], as: UTF8.self)
    }
}

public enum OrbitCBinaryDecoder {
    /// Decodes a complete `ORB3` batch page from a raw borrowed byte buffer inside the synchronous
    /// `orbit_channel_drain_pages` callback window.
    public static func decodePage(
        from rawBuffer: UnsafeRawBufferPointer
    ) throws -> (header: OrbitCBinaryPageHeader, records: [OrbitCBinaryRecord]) {
        guard rawBuffer.count >= 32 else {
            throw OrbitCBinaryDecodeError.bufferTooSmall
        }
        let magic = readU32LE(rawBuffer, at: 0)
        guard magic == OrbitCBinaryPageHeader.expectedMagic else {
            throw OrbitCBinaryDecodeError.invalidMagic(magic)
        }
        let abiMajor = readU16LE(rawBuffer, at: 4)
        guard abiMajor == OrbitCBinaryPageHeader.supportedAbiMajor else {
            throw OrbitCBinaryDecodeError.unsupportedAbiMajor(abiMajor)
        }
        let abiMinor = readU16LE(rawBuffer, at: 6)
        let recordStride = readU16LE(rawBuffer, at: 8)
        guard recordStride >= OrbitCBinaryPageHeader.minimumRecordStride else {
            throw OrbitCBinaryDecodeError.invalidRecordStride(recordStride)
        }
        let streamKind = rawBuffer[10]
        let pageFlags = rawBuffer[11]
        let pageByteLen = readU32LE(rawBuffer, at: 12)
        let recordCount = readU32LE(rawBuffer, at: 16)
        let recordsOffset = readU32LE(rawBuffer, at: 20)
        let payloadOffset = readU32LE(rawBuffer, at: 24)
        let pageGen = readU32LE(rawBuffer, at: 28)

        guard Int(pageByteLen) <= rawBuffer.count, pageByteLen >= 32 else {
            throw OrbitCBinaryDecodeError.bufferTooSmall
        }
        let header = OrbitCBinaryPageHeader(
            magic: magic,
            abiMajor: abiMajor,
            abiMinor: abiMinor,
            recordStride: recordStride,
            streamKind: streamKind,
            pageFlags: pageFlags,
            pageByteLen: pageByteLen,
            recordCount: recordCount,
            recordsOffset: recordsOffset,
            payloadOffset: payloadOffset,
            pageGen: pageGen
        )

        let stride = Int(recordStride)
        let count = Int(recordCount)
        let recStart = Int(recordsOffset)
        let (tableBytes, overflow) = count.multipliedReportingOverflow(by: stride)
        let (tableEnd, endOverflow) = recStart.addingReportingOverflow(tableBytes)
        guard !overflow, !endOverflow, recStart >= 32, tableEnd <= Int(pageByteLen) else {
            throw OrbitCBinaryDecodeError.bufferTooSmall
        }

        var records: [OrbitCBinaryRecord] = []
        records.reserveCapacity(count)

        for idx in 0..<count {
            let base = recStart + idx * stride
            let seq = readU64LE(rawBuffer, at: base + 0)
            let timestampMs = Int64(bitPattern: readU64LE(rawBuffer, at: base + 8))
            let epoch = readU32LE(rawBuffer, at: base + 16)
            let contentRev = readU32LE(rawBuffer, at: base + 20)
            let hostSlot = readU16LE(rawBuffer, at: base + 24)
            let hostGen = readU16LE(rawBuffer, at: base + 26)
            let agentHandle = readU32LE(rawBuffer, at: base + 28)
            let turnSlot = readU32LE(rawBuffer, at: base + 32)
            let recordKind = readU16LE(rawBuffer, at: base + 36)
            let auxCodec = readU16LE(rawBuffer, at: base + 38)
            let flags = readU32LE(rawBuffer, at: base + 40)
            let metricA = readU32LE(rawBuffer, at: base + 44)
            let primOff = readU32LE(rawBuffer, at: base + 48)
            let primLen = readU32LE(rawBuffer, at: base + 52)
            let auxOff = readU32LE(rawBuffer, at: base + 56)
            let auxLen = readU32LE(rawBuffer, at: base + 60)

            let primarySlice = try sliceSpan(rawBuffer, offset: primOff, length: primLen, pageByteLen: pageByteLen)
            guard let primaryUtf8 = String(bytes: primarySlice, encoding: .utf8) else {
                throw OrbitCBinaryDecodeError.invalidUtf8
            }

            let auxSlice = try sliceSpan(rawBuffer, offset: auxOff, length: auxLen, pageByteLen: pageByteLen)
            var rawAuxUtf8: String? = nil
            var auxTlvBytes: [UInt8] = []
            var externalBlob: OrbitCBinaryExternalBlobRef? = nil

            switch auxCodec {
            case 0:
                break
            case 1:
                guard let s = String(bytes: auxSlice, encoding: .utf8) else {
                    throw OrbitCBinaryDecodeError.invalidUtf8
                }
                rawAuxUtf8 = s
            case 2:
                auxTlvBytes = Array(auxSlice)
            case 3:
                guard auxSlice.count == 16 else {
                    throw OrbitCBinaryDecodeError.malformedTlv
                }
                let blobBytes = Array(auxSlice)
                let blobId = blobBytes.withUnsafeBytes { readU64LE($0, at: 0) }
                let pLen = blobBytes.withUnsafeBytes { readU32LE($0, at: 8) }
                let aLen = blobBytes.withUnsafeBytes { readU32LE($0, at: 12) }
                externalBlob = OrbitCBinaryExternalBlobRef(blobId: blobId, primaryLen: pLen, auxLen: aLen)
            default:
                auxTlvBytes = Array(auxSlice)
            }

            records.append(
                OrbitCBinaryRecord(
                    seq: seq,
                    timestampMs: timestampMs,
                    epoch: epoch,
                    contentRev: contentRev,
                    hostSlot: hostSlot,
                    hostGen: hostGen,
                    agentHandle: agentHandle,
                    turnSlot: turnSlot,
                    recordKind: recordKind,
                    auxCodec: auxCodec,
                    flags: flags,
                    metricA: metricA,
                    primaryUtf8: primaryUtf8,
                    rawAuxUtf8: rawAuxUtf8,
                    auxTlvBytes: auxTlvBytes,
                    externalBlobRef: externalBlob
                )
            )
        }

        return (header, records)
    }

    public static func decodePage(from bytes: [UInt8]) throws -> (header: OrbitCBinaryPageHeader, records: [OrbitCBinaryRecord]) {
        try bytes.withUnsafeBytes { try decodePage(from: $0) }
    }

    /// Losslessly decodes `UserPrompt` `(messageId, badges)` from an `auxCodec == 2` TLV slice.
    public static func decodeUserPromptAuxTlv(
        _ tlv: [UInt8]
    ) throws -> (messageId: String, badges: [OrbitCBinaryPromptBadge]) {
        var cursor = TlvCursor(bytes: tlv)
        let msgId = try cursor.readString()
        let count = try cursor.readCount(max: 256)
        var badges: [OrbitCBinaryPromptBadge] = []
        badges.reserveCapacity(count)
        for _ in 0..<count {
            let kind = try cursor.readString()
            let label = try cursor.readString()
            let path = try cursor.readOptionalString()
            badges.append(OrbitCBinaryPromptBadge(kind: kind, label: label, path: path))
        }
        guard cursor.isAtEnd else {
            throw OrbitCBinaryDecodeError.malformedTlv
        }
        return (msgId, badges)
    }

    /// Decodes a binary `OVDL` v1 vector display list (32B header + 36B commands + 28B path segs + UTF-8 pool).
    public static func decodeVectorDisplayList(
        from rawBuffer: UnsafeRawBufferPointer
    ) throws -> OrbitDecodedVectorDisplayList {
        guard rawBuffer.count >= 32 else {
            throw OrbitCBinaryDecodeError.malformedVectorDisplayList
        }
        let magic = readU32LE(rawBuffer, at: 0)
        let version = readU32LE(rawBuffer, at: 4)
        guard magic == OrbitDecodedVectorDisplayList.expectedMagic,
              version == OrbitDecodedVectorDisplayList.expectedVersion else {
            throw OrbitCBinaryDecodeError.malformedVectorDisplayList
        }
        let widthPt = try readFiniteF32LE(rawBuffer, at: 8)
        let heightPt = try readFiniteF32LE(rawBuffer, at: 12)
        let baselinePt = try readFiniteF32LE(rawBuffer, at: 16)
        guard widthPt >= 0, heightPt >= 0 else {
            throw OrbitCBinaryDecodeError.malformedVectorDisplayList
        }
        let cmdCount = Int(readU32LE(rawBuffer, at: 20))
        let segCount = Int(readU32LE(rawBuffer, at: 24))
        let utf8Len = Int(readU32LE(rawBuffer, at: 28))
        guard cmdCount <= 65_536, segCount <= 262_144, utf8Len >= 0 else {
            throw OrbitCBinaryDecodeError.malformedVectorDisplayList
        }

        let cmdBytes = cmdCount * 36
        let segBytes = segCount * 28
        let expectedTotal = 32 + cmdBytes + segBytes + utf8Len
        guard rawBuffer.count == expectedTotal else {
            throw OrbitCBinaryDecodeError.malformedVectorDisplayList
        }

        var commands: [OrbitDecodedVectorCmd] = []
        commands.reserveCapacity(cmdCount)
        var off = 32
        for _ in 0..<cmdCount {
            let rawOp = readU16LE(rawBuffer, at: off)
            guard let op = OrbitDecodedVectorOp(rawValue: rawOp) else {
                throw OrbitCBinaryDecodeError.malformedVectorDisplayList
            }
            let flags = readU16LE(rawBuffer, at: off + 2)
            let rgba = readU32LE(rawBuffer, at: off + 4)
            let x = try readFiniteF32LE(rawBuffer, at: off + 8)
            let y = try readFiniteF32LE(rawBuffer, at: off + 12)
            let w = try readFiniteF32LE(rawBuffer, at: off + 16)
            let h = try readFiniteF32LE(rawBuffer, at: off + 20)
            let paramA = try readFiniteF32LE(rawBuffer, at: off + 24)
            let auxOffset = readU32LE(rawBuffer, at: off + 28)
            let auxCount = readU32LE(rawBuffer, at: off + 32)
            commands.append(
                OrbitDecodedVectorCmd(
                    op: op,
                    flags: flags,
                    rgba: rgba,
                    x: x,
                    y: y,
                    w: w,
                    h: h,
                    paramA: paramA,
                    auxOffset: auxOffset,
                    auxCount: auxCount
                )
            )
            off += 36
        }

        var segments: [OrbitDecodedPathSeg] = []
        segments.reserveCapacity(segCount)
        for _ in 0..<segCount {
            let rawSegOp = readU32LE(rawBuffer, at: off)
            guard let segOp = OrbitDecodedPathSegOp(rawValue: rawSegOp) else {
                throw OrbitCBinaryDecodeError.malformedVectorDisplayList
            }
            let p0 = try readFiniteF32LE(rawBuffer, at: off + 4)
            let p1 = try readFiniteF32LE(rawBuffer, at: off + 8)
            let p2 = try readFiniteF32LE(rawBuffer, at: off + 12)
            let p3 = try readFiniteF32LE(rawBuffer, at: off + 16)
            let p4 = try readFiniteF32LE(rawBuffer, at: off + 20)
            let p5 = try readFiniteF32LE(rawBuffer, at: off + 24)
            segments.append(
                OrbitDecodedPathSeg(op: segOp, p0: p0, p1: p1, p2: p2, p3: p3, p4: p4, p5: p5)
            )
            off += 28
        }

        let utf8Pool = Array(rawBuffer[off..<(off + utf8Len)])
        // Validate bounds and UTF-8 integrity for every text/path command upfront.
        for cmd in commands {
            switch cmd.op {
            case .fillPath, .strokePath:
                let start = Int(cmd.auxOffset)
                let len = Int(cmd.auxCount)
                guard start >= 0, len >= 0, start <= segments.count - len else {
                    throw OrbitCBinaryDecodeError.malformedVectorDisplayList
                }
            case .drawTextRun:
                let start = Int(cmd.auxOffset)
                let len = Int(cmd.auxCount)
                guard start >= 0, len >= 0, start <= utf8Pool.count - len,
                      String(bytes: utf8Pool[start..<(start + len)], encoding: .utf8) != nil else {
                    throw OrbitCBinaryDecodeError.malformedVectorDisplayList
                }
            default:
                break
            }
        }

        return OrbitDecodedVectorDisplayList(
            widthPt: widthPt,
            heightPt: heightPt,
            baselinePt: baselinePt,
            commands: commands,
            segments: segments,
            utf8Pool: utf8Pool
        )
    }

    public static func decodeVectorDisplayList(from bytes: [UInt8]) throws -> OrbitDecodedVectorDisplayList {
        try bytes.withUnsafeBytes { try decodeVectorDisplayList(from: $0) }
    }

    // MARK: - Unaligned-Safe Little-Endian Readers

    private static func sliceSpan(
        _ buf: UnsafeRawBufferPointer,
        offset: UInt32,
        length: UInt32,
        pageByteLen: UInt32
    ) throws -> Slice<UnsafeRawBufferPointer> {
        if length == 0 {
            return buf[0..<0]
        }
        let start = Int(offset)
        let len = Int(length)
        let limit = Int(pageByteLen)
        let (end, overflow) = start.addingReportingOverflow(len)
        guard !overflow, start >= 32, end <= limit else {
            throw OrbitCBinaryDecodeError.outOfBoundsSpan(
                offset: offset,
                length: length,
                pageByteLen: pageByteLen
            )
        }
        return buf[start..<end]
    }

    @inline(__always)
    private static func readU16LE(_ buf: UnsafeRawBufferPointer, at offset: Int) -> UInt16 {
        UInt16(buf[offset]) | (UInt16(buf[offset + 1]) << 8)
    }

    @inline(__always)
    private static func readU32LE(_ buf: UnsafeRawBufferPointer, at offset: Int) -> UInt32 {
        UInt32(buf[offset])
            | (UInt32(buf[offset + 1]) << 8)
            | (UInt32(buf[offset + 2]) << 16)
            | (UInt32(buf[offset + 3]) << 24)
    }

    @inline(__always)
    private static func readU64LE(_ buf: UnsafeRawBufferPointer, at offset: Int) -> UInt64 {
        let lo = UInt64(readU32LE(buf, at: offset))
        let hi = UInt64(readU32LE(buf, at: offset + 4))
        return lo | (hi << 32)
    }

    @inline(__always)
    private static func readFiniteF32LE(_ buf: UnsafeRawBufferPointer, at offset: Int) throws -> Float {
        let f = Float(bitPattern: readU32LE(buf, at: offset))
        guard f.isFinite else {
            throw OrbitCBinaryDecodeError.malformedVectorDisplayList
        }
        return f
    }

    private struct TlvCursor {
        let bytes: [UInt8]
        var pos: Int = 0

        var isAtEnd: Bool { pos == bytes.count }

        mutating func readU8() throws -> UInt8 {
            guard pos < bytes.count else { throw OrbitCBinaryDecodeError.malformedTlv }
            let v = bytes[pos]
            pos += 1
            return v
        }

        mutating func readU32() throws -> UInt32 {
            guard pos + 4 <= bytes.count else { throw OrbitCBinaryDecodeError.malformedTlv }
            let v = UInt32(bytes[pos])
                | (UInt32(bytes[pos + 1]) << 8)
                | (UInt32(bytes[pos + 2]) << 16)
                | (UInt32(bytes[pos + 3]) << 24)
            pos += 4
            return v
        }

        mutating func readCount(max limit: Int) throws -> Int {
            let n = Int(try readU32())
            guard n >= 0, n <= limit else { throw OrbitCBinaryDecodeError.malformedTlv }
            return n
        }

        mutating func readString() throws -> String {
            let len = Int(try readU32())
            guard len >= 0, pos + len <= bytes.count else {
                throw OrbitCBinaryDecodeError.malformedTlv
            }
            let slice = bytes[pos..<(pos + len)]
            pos += len
            guard let str = String(bytes: slice, encoding: .utf8) else {
                throw OrbitCBinaryDecodeError.invalidUtf8
            }
            return str
        }

        mutating func readOptionalString() throws -> String? {
            let present = try readU8()
            if present == 0 { return nil }
            guard present == 1 else { throw OrbitCBinaryDecodeError.malformedTlv }
            return try readString()
        }
    }
}
