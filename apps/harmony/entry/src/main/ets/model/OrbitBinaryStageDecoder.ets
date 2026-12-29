import { util } from '@kit.ArkTS';

/**
 * Orbit Native v3 HarmonyOS Binary Hot-Path Decoders (`DataView` little-endian, zero `JSON.parse`).
 *
 * Decodes:
 * 1. `OrbitBatchPage` (`32B OrbitPageHeaderC` + `64B OrbitRecordHeaderC` stride)
 * 2. `OVDL` v1 Vector Display Lists (`32B OrbitVectorHeaderC` + `36B OrbitVectorCmdC` + `28B OrbitPathSegC`)
 * 3. `orbit-syntax` binary highlight tokens (`8B` header + `20B OrbitSyntaxTokenC`)
 */
export const ORBIT_PAGE_MAGIC_LE: number = 0x3342524f; // "ORB3"
export const ORBIT_ABI_MAJOR_V3: number = 3;
export const ORBIT_PAGE_HEADER_BYTES: number = 32;
export const ORBIT_RECORD_STRIDE_BYTES: number = 64;

export const OVDL_MAGIC_LE: number = 0x4c44564f; // "OVDL"
export const OVDL_VERSION_V1: number = 1;
export const OVDL_HEADER_BYTES: number = 32;
export const OVDL_CMD_STRIDE_BYTES: number = 36;
export const OVDL_SEG_STRIDE_BYTES: number = 28;

export const OVDL_OP_FILL_RECT: number = 1;
export const OVDL_OP_STROKE_RECT: number = 2;
export const OVDL_OP_DRAW_LINE: number = 3;
export const OVDL_OP_FILL_PATH: number = 4;
export const OVDL_OP_STROKE_PATH: number = 5;
export const OVDL_OP_DRAW_TEXT_RUN: number = 6;
export const OVDL_OP_PUSH_CLIP_RECT: number = 7;
export const OVDL_OP_POP_CLIP: number = 8;

export const OVDL_SEG_MOVE_TO: number = 1;
export const OVDL_SEG_LINE_TO: number = 2;
export const OVDL_SEG_QUAD_TO: number = 3;
export const OVDL_SEG_CUBIC_TO: number = 4;
export const OVDL_SEG_CLOSE: number = 5;

const UTF8_DECODER: util.TextDecoder = util.TextDecoder.create('utf-8', { ignoreBOM: true });

export interface OrbitDecodedBinaryRecord {
  seq: number;
  timestampMs: number;
  epoch: number;
  contentRev: number;
  hostSlot: number;
  hostGen: number;
  agentHandle: number;
  turnSlot: number;
  recordKind: number;
  auxCodec: number;
  flags: number;
  metricA: number;
  primaryBytes: Uint8Array;
  auxBytes: Uint8Array;
}

export interface OrbitDecodedBinaryPage {
  abiMajor: number;
  abiMinor: number;
  streamKind: number;
  pageFlags: number;
  pageGen: number;
  records: OrbitDecodedBinaryRecord[];
}

export interface OrbitOvdlCmd {
  op: number;
  flags: number;
  rgba: number;
  x: number;
  y: number;
  w: number;
  h: number;
  paramA: number;
  auxOffset: number;
  auxCount: number;
}

export interface OrbitOvdlPathSeg {
  segOp: number;
  p0: number;
  p1: number;
  p2: number;
  p3: number;
  p4: number;
  p5: number;
}

export class OrbitDecodedOvdl {
  public readonly widthPt: number;
  public readonly heightPt: number;
  public readonly baselinePt: number;
  public readonly commands: OrbitOvdlCmd[];
  public readonly segments: OrbitOvdlPathSeg[];
  public readonly utf8Pool: Uint8Array;

  constructor(
    widthPt: number,
    heightPt: number,
    baselinePt: number,
    commands: OrbitOvdlCmd[],
    segments: OrbitOvdlPathSeg[],
    utf8Pool: Uint8Array
  ) {
    this.widthPt = widthPt;
    this.heightPt = heightPt;
    this.baselinePt = baselinePt;
    this.commands = commands;
    this.segments = segments;
    this.utf8Pool = utf8Pool;
  }

  public textFor(cmd: OrbitOvdlCmd): string {
    if (cmd.auxCount <= 0 || cmd.auxOffset < 0) {
      return '';
    }
    const end = cmd.auxOffset + cmd.auxCount;
    if (end > this.utf8Pool.byteLength) {
      return '';
    }
    const slice = this.utf8Pool.subarray(cmd.auxOffset, end);
    return UTF8_DECODER.decodeToString(slice);
  }
}

export interface OrbitDecodedSyntaxToken {
  utf8Start: number;
  utf8End: number;
  utf16Start: number;
  utf16End: number;
  tokenKind: number;
  flags: number;
}

export interface OrbitDecodedSyntaxHighlight {
  endLexState: number;
  tokens: OrbitDecodedSyntaxToken[];
}

export function decodeOrbitBinaryPage(bytes: Uint8Array): OrbitDecodedBinaryPage | null {
  if (bytes.byteLength < ORBIT_PAGE_HEADER_BYTES) {
    return null;
  }
  const dv = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  const magic = dv.getUint32(0, true);
  if (magic !== ORBIT_PAGE_MAGIC_LE) {
    return null;
  }
  const abiMajor = dv.getUint16(4, true);
  const abiMinor = dv.getUint16(6, true);
  if (abiMajor !== ORBIT_ABI_MAJOR_V3) {
    return null;
  }
  const recordStride = dv.getUint16(8, true);
  const streamKind = dv.getUint8(10);
  const pageFlags = dv.getUint8(11);
  const pageByteLen = dv.getUint32(12, true);
  const recordCount = dv.getUint32(16, true);
  const recordsOffset = dv.getUint32(20, true);
  const payloadOffset = dv.getUint32(24, true);
  const pageGen = dv.getUint32(28, true);

  if (
    recordStride < ORBIT_RECORD_STRIDE_BYTES ||
    recordsOffset < ORBIT_PAGE_HEADER_BYTES ||
    pageByteLen > bytes.byteLength ||
    recordsOffset + recordCount * recordStride > payloadOffset ||
    payloadOffset > pageByteLen
  ) {
    return null;
  }

  const records: OrbitDecodedBinaryRecord[] = [];
  for (let i = 0; i < recordCount; i++) {
    const off = recordsOffset + i * recordStride;
    const seq = Number(dv.getBigUint64(off, true));
    const timestampMs = Number(dv.getBigInt64(off + 8, true));
    const epoch = dv.getUint32(off + 16, true);
    const contentRev = dv.getUint32(off + 20, true);
    const hostSlot = dv.getUint16(off + 24, true);
    const hostGen = dv.getUint16(off + 26, true);
    const agentHandle = dv.getUint32(off + 28, true);
    const turnSlot = dv.getUint32(off + 32, true);
    const recordKind = dv.getUint16(off + 36, true);
    const auxCodec = dv.getUint16(off + 38, true);
    const flags = dv.getUint32(off + 40, true);
    const metricA = dv.getUint32(off + 44, true);
    const pOff = dv.getUint32(off + 48, true);
    const pLen = dv.getUint32(off + 52, true);
    const aOff = dv.getUint32(off + 56, true);
    const aLen = dv.getUint32(off + 60, true);

    if (
      (pLen > 0 && (pOff < payloadOffset || pOff + pLen > pageByteLen)) ||
      (aLen > 0 && (aOff < payloadOffset || aOff + aLen > pageByteLen))
    ) {
      return null;
    }

    records.push({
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
      primaryBytes: pLen > 0 ? bytes.slice(pOff, pOff + pLen) : new Uint8Array(0),
      auxBytes: aLen > 0 ? bytes.slice(aOff, aOff + aLen) : new Uint8Array(0)
    });
  }

  return {
    abiMajor: abiMajor,
    abiMinor: abiMinor,
    streamKind: streamKind,
    pageFlags: pageFlags,
    pageGen: pageGen,
    records: records
  };
}

export function decodeOrbitOvdl(bytes: Uint8Array): OrbitDecodedOvdl | null {
  if (bytes.byteLength < OVDL_HEADER_BYTES) {
    return null;
  }
  const dv = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  if (dv.getUint32(0, true) !== OVDL_MAGIC_LE || dv.getUint32(4, true) !== OVDL_VERSION_V1) {
    return null;
  }
  const widthPt = dv.getFloat32(8, true);
  const heightPt = dv.getFloat32(12, true);
  const baselinePt = dv.getFloat32(16, true);
  if (!Number.isFinite(widthPt) || !Number.isFinite(heightPt) || widthPt <= 0 || heightPt <= 0) {
    return null;
  }
  const cmdCount = dv.getUint32(20, true);
  const segCount = dv.getUint32(24, true);
  const utf8Len = dv.getUint32(28, true);
  if (cmdCount > 65536 || segCount > 262144) {
    return null;
  }
  const expectedTotal =
    OVDL_HEADER_BYTES +
    cmdCount * OVDL_CMD_STRIDE_BYTES +
    segCount * OVDL_SEG_STRIDE_BYTES +
    utf8Len;
  if (expectedTotal !== bytes.byteLength) {
    return null;
  }

  const commands: OrbitOvdlCmd[] = [];
  let cursor = OVDL_HEADER_BYTES;
  for (let i = 0; i < cmdCount; i++) {
    const op = dv.getUint16(cursor, true);
    if (op < 1 || op > 8) {
      return null;
    }
    commands.push({
      op: op,
      flags: dv.getUint16(cursor + 2, true),
      rgba: dv.getUint32(cursor + 4, true),
      x: dv.getFloat32(cursor + 8, true),
      y: dv.getFloat32(cursor + 12, true),
      w: dv.getFloat32(cursor + 16, true),
      h: dv.getFloat32(cursor + 20, true),
      paramA: dv.getFloat32(cursor + 24, true),
      auxOffset: dv.getUint32(cursor + 28, true),
      auxCount: dv.getUint32(cursor + 32, true)
    });
    cursor += OVDL_CMD_STRIDE_BYTES;
  }

  const segments: OrbitOvdlPathSeg[] = [];
  for (let i = 0; i < segCount; i++) {
    const segOp = dv.getUint32(cursor, true);
    if (segOp < 1 || segOp > 5) {
      return null;
    }
    segments.push({
      segOp: segOp,
      p0: dv.getFloat32(cursor + 4, true),
      p1: dv.getFloat32(cursor + 8, true),
      p2: dv.getFloat32(cursor + 12, true),
      p3: dv.getFloat32(cursor + 16, true),
      p4: dv.getFloat32(cursor + 20, true),
      p5: dv.getFloat32(cursor + 24, true)
    });
    cursor += OVDL_SEG_STRIDE_BYTES;
  }

  const pool = bytes.slice(cursor, cursor + utf8Len);
  return new OrbitDecodedOvdl(
    widthPt,
    heightPt,
    Number.isFinite(baselinePt) ? baselinePt : 0,
    commands,
    segments,
    pool
  );
}

export function decodeOrbitSyntaxBinary(bytes: Uint8Array): OrbitDecodedSyntaxHighlight | null {
  if (bytes.byteLength < 8) {
    return null;
  }
  const dv = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  const endLexState = dv.getUint32(0, true);
  const count = dv.getUint32(4, true);
  if (8 + count * 20 > bytes.byteLength) {
    return null;
  }
  const tokens: OrbitDecodedSyntaxToken[] = [];
  for (let i = 0; i < count; i++) {
    const off = 8 + i * 20;
    tokens.push({
      utf8Start: dv.getUint32(off, true),
      utf8End: dv.getUint32(off + 4, true),
      utf16Start: dv.getUint32(off + 8, true),
      utf16End: dv.getUint32(off + 12, true),
      tokenKind: dv.getUint16(off + 16, true),
      flags: dv.getUint16(off + 18, true)
    });
  }
  return {
    endLexState: endLexState,
    tokens: tokens
  };
}
