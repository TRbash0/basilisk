import { readFileSync } from "node:fs";
import type { Range } from "./bytecode.ts";

export interface Artifact {
  /** Runtime bytecode as built. Immutables are zero, unlinked library addresses are placeholders. */
  code: string;
  immutables: Range[];
  libraries: Range[];
}

/** Reads a Foundry, Hardhat or solc artifact. Immutable positions are only present in Foundry and solc output. */
export function parseArtifact(json: any): Artifact {
  const deployed = json?.evm?.deployedBytecode ?? json?.deployedBytecode;
  const code = typeof deployed === "string" ? deployed : deployed?.object;
  if (typeof code !== "string" || code.replace(/^0x/, "") === "") {
    throw new Error("no deployed bytecode in the artifact; is it an interface or an abstract contract?");
  }
  const links = deployed.linkReferences ?? json.deployedLinkReferences ?? {};
  return {
    code,
    immutables: Object.values(deployed.immutableReferences ?? {}).flat() as Range[],
    libraries: Object.values(links).flatMap((file) => Object.values(file as object).flat()) as Range[],
  };
}

export const readArtifact = (path: string): Artifact => parseArtifact(JSON.parse(readFileSync(path, "utf8")));
