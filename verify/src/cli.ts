#!/usr/bin/env node
import { parseArgs } from "node:util";
import { createPublicClient, http, isAddress } from "viem";
import { readArtifact } from "./artifact.ts";
import { codeHash, compareCode, compareWithArtifact, type Comparison } from "./compare.ts";

const usage = `basilisk-verify: is the code on chain the code in this repository?

  basilisk-verify artifact <address> <artifact.json> --rpc <url>
  basilisk-verify compare  <address> <address> --rpc <url> [--rpc-b <url>]
  basilisk-verify hash     <address> --rpc <url>

  --json     machine-readable output
  --exact    also require identical compiler metadata

Exit status: 0 match, 1 mismatch, 2 error. It only reads: one eth_getCode per address.`;

async function code(address: string | undefined, rpc: string | undefined): Promise<string> {
  if (!address || !isAddress(address)) throw new Error(`not an address: ${address ?? "(missing)"}`);
  if (!rpc) throw new Error("--rpc is required");
  const result = await createPublicClient({ transport: http(rpc) }).getCode({ address });
  if (!result) throw new Error(`there is no contract at ${address} on this chain`);
  return result;
}

function print(result: Comparison, exact: boolean): void {
  const verdict = result.match ? (result.exact ? "MATCH, metadata included" : "MATCH") : "MISMATCH";
  console.log(exact && result.match && !result.exact ? "MISMATCH, only the metadata differs" : verdict);
  console.log(`  first   ${result.hashes[0]}  ${result.sizes[0]} bytes`);
  console.log(`  second  ${result.hashes[1]}  ${result.sizes[1]} bytes`);
  if (result.firstDifference !== null) console.log(`  first difference at byte ${result.firstDifference}`);
  for (const { at, value } of result.immutables) console.log(`  immutable at ${at}: ${value}`);
  for (const { at, value } of result.libraries) console.log(`  library at ${at}: ${value}`);
}

async function main(): Promise<number> {
  const { values, positionals } = parseArgs({
    allowPositionals: true,
    options: {
      rpc: { type: "string" },
      "rpc-b": { type: "string" },
      json: { type: "boolean", default: false },
      exact: { type: "boolean", default: false },
      help: { type: "boolean", short: "h", default: false },
    },
  });
  const [command, first, second] = positionals;
  if (values.help || !command) {
    console.log(usage);
    return values.help ? 0 : 2;
  }
  if (command === "hash") {
    const hash = codeHash(await code(first, values.rpc));
    console.log(values.json ? JSON.stringify({ address: first, hash }) : hash);
    return 0;
  }
  let result: Comparison;
  if (command === "artifact") {
    if (!second) throw new Error("the path of a build artifact is missing");
    const artifact = readArtifact(second);
    result = compareWithArtifact(await code(first, values.rpc), artifact);
  } else if (command === "compare") {
    result = compareCode(await code(first, values.rpc), await code(second, values["rpc-b"] ?? values.rpc));
  } else {
    throw new Error(`unknown command: ${command}`);
  }
  if (values.json) console.log(JSON.stringify(result, null, 2));
  else print(result, values.exact);
  return result.match && (result.exact || !values.exact) ? 0 : 1;
}

main().then(
  (status) => (process.exitCode = status),
  (error: unknown) => {
    // viem puts the RPC URL, which may hold an API key, into its messages.
    const message = error instanceof Error ? ((error as { shortMessage?: string }).shortMessage ?? error.message) : String(error);
    console.error(`error: ${message}`);
    process.exitCode = 2;
  },
);
