import { keccak256, type Hex } from "viem";
import type { Artifact } from "./artifact.ts";
import { mask, metadataLength, read, strip0x, withoutMetadata, type Range } from "./bytecode.ts";

export interface Comparison {
  match: boolean;
  /** Both sides also carry the same compiler metadata, which includes a hash of the source files. */
  exact: boolean;
  hashes: [Hex, Hex];
  sizes: [number, number];
  firstDifference: number | null;
  /** Values found on chain in slots that the build leaves open. Check them yourself. */
  immutables: { at: number; value: string }[];
  libraries: { at: number; value: string }[];
}

export const codeHash = (code: string): Hex => keccak256(`0x${withoutMetadata(code)}`);

function firstDifference(a: string, b: string): number | null {
  if (a === b) return null;
  let i = 0;
  while (i < a.length && i < b.length && a[i] === b[i]) i++;
  return Math.floor(i / 2);
}

export function compareCode(a: string, b: string): Comparison {
  const [x, y] = [withoutMetadata(a), withoutMetadata(b)];
  return {
    match: x === y,
    exact: strip0x(a).toLowerCase() === strip0x(b).toLowerCase(),
    hashes: [codeHash(a), codeHash(b)],
    sizes: [x.length / 2, y.length / 2],
    firstDifference: firstDifference(x, y),
    immutables: [],
    libraries: [],
  };
}

/** Compares code from the chain with a build, ignoring only the slots the compiler says are filled in later. */
export function compareWithArtifact(onChain: string, artifact: Artifact): Comparison {
  const open = [...artifact.immutables, ...artifact.libraries];
  const size = strip0x(onChain).length / 2;
  // A different length means different code. Then the recorded positions mean nothing.
  const usable = size === strip0x(artifact.code).length / 2 || sameWithoutMetadata(onChain, artifact.code);
  if (!usable) return compareCode(onChain, mask(artifact.code, open));
  const values = (ranges: Range[]) =>
    ranges.map((r) => ({ at: r.start, value: read(onChain, r) })).sort((p, q) => p.at - q.at);
  return {
    ...compareCode(mask(onChain, open), mask(artifact.code, open)),
    immutables: values(artifact.immutables),
    libraries: values(artifact.libraries),
  };
}

const sameWithoutMetadata = (a: string, b: string): boolean =>
  strip0x(a).length / 2 - metadataLength(a) === strip0x(b).length / 2 - metadataLength(b);
