/** A byte range that legitimately differs between a build artifact and the chain. */
export interface Range {
  start: number;
  length: number;
}

export const strip0x = (hex: string): string => (hex.startsWith("0x") ? hex.slice(2) : hex);

/**
 * Length in bytes of the metadata that solc appends: a CBOR map, followed by its length in two bytes.
 * Zero if the code does not end in one. The map must start with 0xa1..0xa4 and name a key solc uses, so that
 * ordinary code which happens to end in a plausible length is left alone.
 */
export function metadataLength(hex: string): number {
  const code = strip0x(hex).toLowerCase();
  if (code.length < 8 || code.length % 2 !== 0) return 0;
  const bytes = parseInt(code.slice(-4), 16) + 2;
  if (bytes * 2 > code.length) return 0;
  const cbor = code.slice(-bytes * 2, -4);
  const isMap = /^a[1-4]/.test(cbor);
  const knownKey = ["64736f6c63", "6469706673", "65627a7a7230", "65627a7a7231", "6c6578706572696d656e74616c"];
  return isMap && knownKey.some((key) => cbor.includes(key)) ? bytes : 0;
}

export function withoutMetadata(hex: string): string {
  const code = strip0x(hex).toLowerCase();
  return code.slice(0, code.length - metadataLength(code) * 2);
}

/** Replaces the ranges with zeros. Works on unlinked artifacts too, whose library slots are not hex. */
export function mask(hex: string, ranges: Range[]): string {
  let code = strip0x(hex);
  for (const { start, length } of ranges) {
    if (start < 0 || (start + length) * 2 > code.length) throw new RangeError(`range ${start}+${length} is outside the code`);
    code = code.slice(0, start * 2) + "00".repeat(length) + code.slice((start + length) * 2);
  }
  return code;
}

export const read = (hex: string, { start, length }: Range): string =>
  "0x" + strip0x(hex).slice(start * 2, (start + length) * 2);
