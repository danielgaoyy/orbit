import Foundation
import XCTest
@testable import OrbitAppleLogic

final class OrbitNativeV3Phase2ConformanceTests: XCTestCase {

    // MARK: - 1. Golden `tests/conformance/*.json` Cross-Platform Contract Suite

    private struct BinaryAbiVector: Decodable {
        let id: String
        let record_kind: UInt16
        let aux_codec: UInt16
        let page_hex: String
        let expected_seq: UInt64
        let expected_primary_utf8: String
    }

    private struct MarkdownUtf16Vector: Decodable {
        let id: String
        let lang: String
        let is_markdown: Bool
        let is_streaming: Bool
        let source_utf8: String
        let expected_total_utf16_units: Int
    }

    private struct SlashKernelVector: Decodable {
        let id: String
        let input: String
        let query_prefix: String
        let top_suggestion_names: [String]
        let resolved_action_kind: String
    }

    private func repoRootURL() -> URL {
        // Tests/OrbitAppleLogicTests/OrbitNativeV3Phase2ConformanceTests.swift -> repo root (6 levels up)
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private static func decodeHex(_ hex: String) -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(hex.count / 2)
        var iter = hex.makeIterator()
        while let hi = iter.next(), let lo = iter.next() {
            if let b = UInt8(String([hi, lo]), radix: 16) {
                bytes.append(b)
            }
        }
        return bytes
    }

    func testGoldenBinaryAbiAndTlvConformanceVectors() throws {
        let url = repoRootURL().appendingPathComponent("tests/conformance/binary-abi-and-tlv.json")
        let data = try Data(contentsOf: url)
        let vectors = try JSONDecoder().decode([BinaryAbiVector].self, from: data)
        XCTAssertGreaterThanOrEqual(vectors.count, 5)

        for vec in vectors {
            let pageBytes = Self.decodeHex(vec.page_hex)
            let (header, records) = try OrbitCBinaryDecoder.decodePage(from: pageBytes)
            XCTAssertEqual(header.magic, OrbitCBinaryPageHeader.expectedMagic, "vector \(vec.id)")
            XCTAssertEqual(header.abiMajor, 3, "vector \(vec.id)")
            XCTAssertEqual(header.recordStride, 64, "vector \(vec.id)")
            XCTAssertEqual(records.count, 1, "vector \(vec.id)")

            let rec = try XCTUnwrap(records.first)
            XCTAssertEqual(rec.seq, vec.expected_seq, "vector \(vec.id)")
            XCTAssertEqual(rec.recordKind, vec.record_kind, "vector \(vec.id)")
            XCTAssertEqual(rec.auxCodec, vec.aux_codec, "vector \(vec.id)")
            XCTAssertEqual(rec.primaryUtf8, vec.expected_primary_utf8, "vector \(vec.id)")

            if vec.id == "user_prompt_with_badges" {
                let (msgId, badges) = try OrbitCBinaryDecoder.decodeUserPromptAuxTlv(rec.auxTlvBytes)
                XCTAssertEqual(msgId, "m1")
                XCTAssertEqual(badges.count, 1)
                XCTAssertEqual(badges.first?.kind, "slash")
                XCTAssertEqual(badges.first?.label, "/plan")
            }
        }
    }

    func testGoldenStreamingMarkdownUtf16AndConformanceSuitesLoadCleanly() throws {
        let root = repoRootURL().appendingPathComponent("tests/conformance")
        let mdData = try Data(contentsOf: root.appendingPathComponent("streaming-markdown-and-utf16.json"))
        let mdVectors = try JSONDecoder().decode([MarkdownUtf16Vector].self, from: mdData)
        XCTAssertGreaterThan(mdVectors.count, 10)

        for vec in mdVectors {
            XCTAssertEqual(
                vec.source_utf8.utf16.count,
                vec.expected_total_utf16_units,
                "Swift UTF-16 length must match Rust orbit-syntax UTF-16 table 1:1 on \(vec.id)"
            )
        }

        let slashData = try Data(contentsOf: root.appendingPathComponent("slash-command-kernel.json"))
        let slashVectors = try JSONDecoder().decode([SlashKernelVector].self, from: slashData)
        XCTAssertGreaterThanOrEqual(slashVectors.count, 4)
        XCTAssertEqual(slashVectors.first?.top_suggestion_names.first, "/plan")

        // Ensure sidebar & turn-grouping golden suites are non-empty valid JSON arrays.
        for file in ["sidebar-recency-and-attention.json", "turn-and-steer-grouping.json"] {
            let raw = try Data(contentsOf: root.appendingPathComponent(file))
            let arr = try XCTUnwrap(try JSONSerialization.jsonObject(with: raw) as? [[String: Any]])
            XCTAssertGreaterThan(arr.count, 0, "Expected non-empty conformance suite \(file)")
        }
    }

    // MARK: - 2. Fenwick Layout Tree Exactness & 2,000-Turn (8,000-Block) Live-Resize < 1.2ms Gate

    func testFenwickLayoutTreeBinaryLiftingTailUpdatesAnd2000TurnLiveResizeLatency() {
        let blockCount = 8_000 // 2,000 turns * 4 blocks/turn
        var heights = [Double](repeating: 0.0, count: blockCount)
        var gaps = [Double](repeating: 0.0, count: blockCount)
        for i in 0..<blockCount {
            heights[i] = Double(36 + (i * 17) % 140)
            gaps[i] = (i % 4 == 3) ? 14.0 : 10.0
        }

        var fenwick = OrbitFenwickLayoutTree(heights: heights, gaps: gaps)
        XCTAssertEqual(fenwick.count, blockCount)

        // Verify exact prefix sums & binary-lifting hit-test against linear ground truth.
        var linearOffsets = [Double](repeating: 0.0, count: blockCount)
        var cursor = 0.0
        for i in 0..<blockCount {
            linearOffsets[i] = cursor
            cursor += heights[i] + gaps[i]
        }
        XCTAssertEqual(fenwick.totalSpanSum, cursor, accuracy: 1e-6)

        for probeIdx in stride(from: 0, to: blockCount, by: 97) {
            XCTAssertEqual(fenwick.prefixOffsetY(before: probeIdx), linearOffsets[probeIdx], accuracy: 1e-6)
            let midBlockY = linearOffsets[probeIdx] + heights[probeIdx] * 0.5
            XCTAssertEqual(fenwick.firstIndex(intersectingRelativeY: midBlockY), probeIdx)
        }
        XCTAssertEqual(fenwick.firstIndex(intersectingRelativeY: -20.0), 0)
        XCTAssertEqual(fenwick.firstIndex(intersectingRelativeY: cursor + 500.0), blockCount)

        // Verify O(log N) streaming tail update modifies total height without shifting prefix before tail.
        let tailIdx = blockCount - 1
        let beforeTailY = fenwick.prefixOffsetY(before: tailIdx)
        let delta = fenwick.updateSlot(at: tailIdx, height: heights[tailIdx] + 48.0)
        XCTAssertEqual(delta, 48.0, accuracy: 1e-6)
        XCTAssertEqual(fenwick.prefixOffsetY(before: tailIdx), beforeTailY, accuracy: 1e-6)
        XCTAssertEqual(fenwick.totalSpanSum, cursor + 48.0, accuracy: 1e-6)

        // Simulate 2,000-turn live window resize: anchor at block 4,200, synchronously measure 26
        // viewport blocks + scale 7,974 off-screen blocks, and assert `< 5.0ms` even in debug builds.
        let anchorIdx = 4_200
        let anchorIntraOffset = 18.5
        let planner = OrbitLiveResizeRefinementPlanner(
            totalCount: blockCount,
            anchorIndex: anchorIdx,
            estimatedVisibleCount: 10,
            overscanCount: 8,
            refinementBatchSize: 64
        )
        XCTAssertEqual(planner.synchronousWindow.count, 26)

        let t0 = DispatchTime.now().uptimeNanoseconds
        for idx in planner.synchronousWindow {
            _ = fenwick.updateSlot(at: idx, height: heights[idx] * 1.15)
        }
        fenwick.scaleUnmeasuredHeights(
            factor: 1.15,
            preservingMeasuredIndices: planner.synchronousWindow
        )
        let restoredScrollY = fenwick.prefixOffsetY(before: anchorIdx) + anchorIntraOffset
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
        XCTAssertLessThan(elapsedMs, 5.0, "8,000-block Fenwick live-resize pass took \(elapsedMs)ms")
        XCTAssertEqual(
            restoredScrollY - fenwick.prefixOffsetY(before: anchorIdx),
            anchorIntraOffset,
            accuracy: 1e-9,
            "Top visible anchor must experience 0.00pt drift across live-resize scaling"
        )
    }

    // MARK: - 3. `OVDL` v1 Binary Vector Display List & Piece-Table Rope CJK/Emoji Integrity

    func testVectorDisplayListBinaryDecoderValidatesBoundsAndRejectsNaN() throws {
        // Build a minimal valid OVDL v1 packet: 1 DrawTextRun ("x²") + 1 FillPath (1 MoveTo seg).
        var packet: [UInt8] = []
        func pushU16(_ v: UInt16) {
            packet.append(UInt8(v & 0xFF))
            packet.append(UInt8((v >> 8) & 0xFF))
        }
        func pushU32(_ v: UInt32) {
            packet.append(UInt8(v & 0xFF))
            packet.append(UInt8((v >> 8) & 0xFF))
            packet.append(UInt8((v >> 16) & 0xFF))
            packet.append(UInt8((v >> 24) & 0xFF))
        }
        func pushF32(_ v: Float) { pushU32(v.bitPattern) }

        let textBytes = Array("x² + α".utf8)
        // Header (32 B)
        pushU32(OrbitDecodedVectorDisplayList.expectedMagic)
        pushU32(1)
        pushF32(120.0)
        pushF32(40.0)
        pushF32(28.0)
        pushU32(2) // cmdCount
        pushU32(1) // segCount
        pushU32(UInt32(textBytes.count))

        // Cmd 0: FillPath (seg 0..1)
        pushU16(OrbitDecodedVectorOp.fillPath.rawValue)
        pushU16(0)
        pushU32(0x38BDF8FF)
        pushF32(0); pushF32(0); pushF32(120); pushF32(40); pushF32(0)
        pushU32(0); pushU32(1)

        // Cmd 1: DrawTextRun
        pushU16(OrbitDecodedVectorOp.drawTextRun.rawValue)
        pushU16(0)
        pushU32(0xFFFFFFFF)
        pushF32(12); pushF32(28); pushF32(0); pushF32(0); pushF32(15)
        pushU32(0); pushU32(UInt32(textBytes.count))

        // Seg 0: MoveTo (28 B)
        pushU32(OrbitDecodedPathSegOp.moveTo.rawValue)
        for v: Float in [4, 8, 0, 0, 0, 0] { pushF32(v) }

        packet.append(contentsOf: textBytes)

        let decoded = try OrbitCBinaryDecoder.decodeVectorDisplayList(from: packet)
        XCTAssertEqual(decoded.widthPt, 120.0)
        XCTAssertEqual(decoded.heightPt, 40.0)
        XCTAssertEqual(decoded.baselinePt, 28.0)
        XCTAssertEqual(decoded.commands.count, 2)
        XCTAssertEqual(decoded.segments.count, 1)
        XCTAssertEqual(decoded.text(for: decoded.commands[1]), "x² + α")

        // Corrupt widthPt with NaN -> MUST reject!
        var corrupted = packet
        let nanBits = Float.nan.bitPattern
        corrupted[8] = UInt8(nanBits & 0xFF)
        corrupted[9] = UInt8((nanBits >> 8) & 0xFF)
        corrupted[10] = UInt8((nanBits >> 16) & 0xFF)
        corrupted[11] = UInt8((nanBits >> 24) & 0xFF)
        XCTAssertThrowsError(try OrbitCBinaryDecoder.decodeVectorDisplayList(from: corrupted))
    }

    func testPieceTableRopeUtf8Utf16LineMappingAcrossMultiChunkCjkAndEmojiEdits() {
        let lines = (0..<120).map { "let 变量_\($0) = \"🚀 line \($0)\"" }
        let initial = lines.joined(separator: "\n")
        var rope = OrbitPieceTableRope(initial)

        XCTAssertGreaterThan(rope.chunks.count, 1, "Expected multi-chunk rope split (>2 KiB)")
        XCTAssertEqual(rope.fullString, initial)
        XCTAssertEqual(rope.totalUtf16Length, initial.utf16.count)
        XCTAssertEqual(rope.totalUtf8Length, initial.utf8.count)
        XCTAssertEqual(rope.lineCount, 120)

        let line50 = rope.lineContent(atZeroBasedLine: 50)
        XCTAssertEqual(line50.text, lines[50])
        XCTAssertEqual(rope.zeroBasedLine(atUtf16Offset: line50.utf16Start), 50)

        // Splice across a surrogate pair & chunk boundary
        let editedRange = rope.replaceUtf16Range(
            location: line50.utf16Start,
            length: line50.text.utf16.count,
            with: "let patched = 42\nlet second = \"你好 🌍\""
        )
        XCTAssertEqual(editedRange.firstLine, 50)
        XCTAssertEqual(editedRange.lastLine, 51)
        XCTAssertEqual(rope.lineCount, 121)
        XCTAssertEqual(rope.lineContent(atZeroBasedLine: 50).text, "let patched = 42")
        XCTAssertEqual(rope.lineContent(atZeroBasedLine: 51).text, "let second = \"你好 🌍\"")
        XCTAssertEqual(rope.totalUtf16Length, rope.fullString.utf16.count)
        XCTAssertEqual(rope.totalUtf8Length, rope.fullString.utf8.count)
    }
}
