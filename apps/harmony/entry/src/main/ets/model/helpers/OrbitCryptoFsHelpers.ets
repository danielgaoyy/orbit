/**
 * Shared UTF-8, SHA-1 digest, and async CoreFileKit helpers for HarmonyOS disk caches.
 *
 * Used by both `OrbitDiagramSvgCache` and `OrbitPromptImageCache` so cryptographic hashing,
 * encoder reuse, directory creation, and chunked atomic writes live in one authoritative place.
 */

import { util } from '@kit.ArkTS';
import { fileIo } from '@kit.CoreFileKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';

const SHA1_SEP_ZERO_BYTE: Uint8Array = new Uint8Array([0]);
const SHA1_HEX_DIGITS: string = '0123456789abcdef';
const DEFAULT_WRITE_CHUNK_BYTES: number = 64 * 1024;

let sharedUtf8Encoder: util.TextEncoder | null = null;

export function getSharedUtf8Encoder(): util.TextEncoder {
  if (sharedUtf8Encoder === null) {
    sharedUtf8Encoder = new util.TextEncoder();
  }
  return sharedUtf8Encoder;
}

export function utf8BytesOf(input: string): Uint8Array {
  if (input.length === 0) {
    return new Uint8Array(0);
  }
  return getSharedUtf8Encoder().encodeInto(input);
}

function rotl32(x: number, n: number): number {
  return ((x << n) | (x >>> (32 - n))) >>> 0;
}

function readPaddedSha1Byte(
  primary: Uint8Array,
  suffix: Uint8Array | undefined,
  totalLen: number,
  paddedLen: number,
  highBits: number,
  lowBits: number,
  idx: number
): number {
  const primaryLen = primary.byteLength;
  if (idx < primaryLen) {
    return primary[idx];
  }
  if (suffix !== undefined) {
    if (idx === primaryLen) {
      return 0;
    }
    const sIdx = idx - primaryLen - 1;
    if (sIdx < suffix.byteLength) {
      return suffix[sIdx];
    }
  }
  if (idx === totalLen) {
    return 0x80;
  }
  const tailStart = paddedLen - 8;
  if (idx >= tailStart) {
    const shift = (7 - (idx - tailStart)) * 8;
    if (shift >= 32) {
      return (highBits >>> (shift - 32)) & 0xFF;
    }
    return (lowBits >>> shift) & 0xFF;
  }
  return 0;
}

export function computeSha1HexFromBytes(primary: Uint8Array, suffix?: Uint8Array): string {
  const primaryLen = primary.byteLength;
  const totalLen = suffix !== undefined ? primaryLen + 1 + suffix.byteLength : primaryLen;
  const bitLen = totalLen * 8;
  const paddedLen = Math.ceil((totalLen + 9) / 64) * 64;
  const highBits = Math.floor(bitLen / 4294967296);
  const lowBits = bitLen >>> 0;

  let h0: number = 0x67452301;
  let h1: number = 0xEFCDAB89;
  let h2: number = 0x98BADCFE;
  let h3: number = 0x10325476;
  let h4: number = 0xC3D2E1F0;
  const w = new Uint32Array(80);

  for (let offset = 0; offset < paddedLen; offset += 64) {
    if (offset + 64 <= primaryLen) {
      for (let i = 0; i < 16; i++) {
        const idx = offset + i * 4;
        w[i] = (
          ((primary[idx] << 24) |
            (primary[idx + 1] << 16) |
            (primary[idx + 2] << 8) |
            primary[idx + 3]) >>> 0
        );
      }
    } else {
      for (let i = 0; i < 16; i++) {
        const idx = offset + i * 4;
        const b0 = readPaddedSha1Byte(primary, suffix, totalLen, paddedLen, highBits, lowBits, idx);
        const b1 = readPaddedSha1Byte(primary, suffix, totalLen, paddedLen, highBits, lowBits, idx + 1);
        const b2 = readPaddedSha1Byte(primary, suffix, totalLen, paddedLen, highBits, lowBits, idx + 2);
        const b3 = readPaddedSha1Byte(primary, suffix, totalLen, paddedLen, highBits, lowBits, idx + 3);
        w[i] = (((b0 << 24) | (b1 << 16) | (b2 << 8) | b3) >>> 0);
      }
    }
    for (let i = 16; i < 80; i++) {
      w[i] = rotl32(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1);
    }

    let a = h0;
    let b = h1;
    let c = h2;
    let d = h3;
    let e = h4;

    for (let i = 0; i < 80; i++) {
      let f = 0;
      let k = 0;
      if (i < 20) {
        f = ((b & c) | ((~b) & d)) >>> 0;
        k = 0x5A827999;
      } else if (i < 40) {
        f = (b ^ c ^ d) >>> 0;
        k = 0x6ED9EBA1;
      } else if (i < 60) {
        f = ((b & c) | (b & d) | (c & d)) >>> 0;
        k = 0x8F1BBCDC;
      } else {
        f = (b ^ c ^ d) >>> 0;
        k = 0xCA62C1D6;
      }
      const temp = (rotl32(a, 5) + f + e + k + w[i]) >>> 0;
      e = d;
      d = c;
      c = rotl32(b, 30);
      b = a;
      a = temp;
    }

    h0 = (h0 + a) >>> 0;
    h1 = (h1 + b) >>> 0;
    h2 = (h2 + c) >>> 0;
    h3 = (h3 + d) >>> 0;
    h4 = (h4 + e) >>> 0;
  }

  return (
    h0.toString(16).padStart(8, '0') +
    h1.toString(16).padStart(8, '0') +
    h2.toString(16).padStart(8, '0') +
    h3.toString(16).padStart(8, '0') +
    h4.toString(16).padStart(8, '0')
  );
}

export function bytesToHexLower(bytes: Uint8Array): string {
  let out: string = '';
  for (let i = 0; i < bytes.byteLength; i++) {
    const b: number = bytes[i];
    out += SHA1_HEX_DIGITS.charAt((b >>> 4) & 0x0f);
    out += SHA1_HEX_DIGITS.charAt(b & 0x0f);
  }
  return out;
}

export async function computeSha1HexFromBytesAsync(
  primary: Uint8Array,
  suffix?: Uint8Array
): Promise<string> {
  try {
    if (canIUse('SystemCapability.Security.CryptoFramework.MessageDigest')) {
      // @SuppressWarnings syscap
      const md: cryptoFramework.Md = cryptoFramework.createMd('SHA1');
      if (primary.byteLength > 0) {
        // @SuppressWarnings syscap
        await md.update({ data: primary });
      }
      if (suffix !== undefined) {
        // @SuppressWarnings syscap
        await md.update({ data: SHA1_SEP_ZERO_BYTE });
        if (suffix.byteLength > 0) {
          // @SuppressWarnings syscap
          await md.update({ data: suffix });
        }
      }
      // @SuppressWarnings syscap
      const digestBlob: cryptoFramework.DataBlob = await md.digest();
      if (digestBlob.data.byteLength === 20) {
        return bytesToHexLower(digestBlob.data);
      }
    }
  } catch (_err) {
    // Fall back to deterministic pure-ArkTS SHA-1 in restricted/test environments.
  }
  return computeSha1HexFromBytes(primary, suffix);
}

export function computeSha1HexString(input: string): string {
  return computeSha1HexFromBytes(utf8BytesOf(input));
}

export async function fileExistsAsync(path: string): Promise<boolean> {
  try {
    return await fileIo.access(path);
  } catch (_err) {
    return false;
  }
}

export async function tryUnlinkAsync(path: string): Promise<void> {
  try {
    if (await fileIo.access(path)) {
      await fileIo.unlink(path);
    }
  } catch (_err) {
    // Best-effort cleanup.
  }
}

export async function ensureDirExistsAsync(dirPath: string): Promise<boolean> {
  try {
    const exists: boolean = await fileIo.access(dirPath);
    if (!exists) {
      await fileIo.mkdir(dirPath);
    }
    return true;
  } catch (_err) {
    try {
      await fileIo.mkdir(dirPath);
      return true;
    } catch (_mkErr) {
      return await fileExistsAsync(dirPath);
    }
  }
}

export async function writeAllBytesAsync(
  fd: number,
  bytes: Uint8Array,
  chunkBytes: number = DEFAULT_WRITE_CHUNK_BYTES
): Promise<void> {
  const totalBytes: number = bytes.byteLength;
  const maxChunk: number = chunkBytes > 0 ? chunkBytes : DEFAULT_WRITE_CHUNK_BYTES;
  let writtenTotal: number = 0;
  const canPassWholeBuffer: boolean =
    bytes.buffer instanceof ArrayBuffer &&
    bytes.byteOffset === 0 &&
    bytes.byteLength === bytes.buffer.byteLength &&
    totalBytes <= maxChunk;
  while (writtenTotal < totalBytes) {
    const remaining: number = totalBytes - writtenTotal;
    const chunkLen: number = Math.min(remaining, maxChunk);
    const chunk: ArrayBuffer = (canPassWholeBuffer && writtenTotal === 0)
      ? (bytes.buffer as ArrayBuffer)
      : (bytes.buffer.slice(
          bytes.byteOffset + writtenTotal,
          bytes.byteOffset + writtenTotal + chunkLen
        ) as ArrayBuffer);
    let written: number = 0;
    try {
      written = await fileIo.write(fd, chunk);
    } catch (err) {
      throw err as Error;
    }
    if (
      typeof written !== 'number' ||
      !Number.isFinite(written) ||
      written <= 0 ||
      written > chunkLen
    ) {
      throw new Error(`Short write: wrote ${writtenTotal}/${totalBytes} bytes`);
    }
    writtenTotal += written;
  }
}
