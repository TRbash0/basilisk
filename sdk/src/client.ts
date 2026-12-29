import { encodeFunctionData, type Address, type Hex, type PublicClient } from "viem";
import { basiliskAbi } from "./abi.ts";
import { advance, secondsUntilInstant, type MeterConfig, type MeterState } from "./meter.ts";

export const claimStatus = ["none", "pending", "held", "released", "clawedBack"] as const;
export type ClaimStatus = (typeof claimStatus)[number];

export interface Claim {
  id: bigint;
  status: ClaimStatus;
  asset: Address;
  to: Address;
  source: Address;
  amount: bigint;
  /** Unix time from which the claim can be released. */
  releaseAt: bigint;
}

/** Read access to one Basilisk instance. It never signs or sends anything. */
export function createBasilisk(client: PublicClient, address: Address) {
  const contract = { address, abi: basiliskAbi } as const;

  async function config(asset: Address, blockNumber?: bigint): Promise<MeterConfig & { delay: bigint }> {
    const c = await client.readContract({ ...contract, functionName: "configOf", args: [asset], blockNumber });
    return { floor: c.floor, limitBps: BigInt(c.limitBps), window: BigInt(c.window), delay: BigInt(c.delay) };
  }

  /** The meter, moved forward to the time of the latest block. */
  async function meter(asset: Address): Promise<{ state: MeterState; config: MeterConfig; now: bigint }> {
    const block = await client.getBlock();
    const [cfg, stored] = await Promise.all([
      config(asset, block.number),
      client.readContract({ ...contract, functionName: "meterOf", args: [asset], blockNumber: block.number }),
    ]);
    const state = { ...stored, updatedAt: BigInt(stored.updatedAt) };
    return { state: advance(state, cfg, block.timestamp), config: cfg, now: block.timestamp };
  }

  async function claim(id: bigint): Promise<Claim> {
    const c = await client.readContract({ ...contract, functionName: "claimOf", args: [id] });
    return {
      id,
      status: claimStatus[c.status] ?? "none",
      asset: c.asset,
      to: c.to,
      source: c.source,
      amount: c.amount,
      releaseAt: BigInt(c.releaseAt),
    };
  }

  return {
    config,
    meter,
    claim,

    /** What the contract would answer right now, gazes and freezes included. */
    async quote(asset: Address, to: Address, amount: bigint): Promise<{ instant: bigint; delayed: bigint }> {
      const [instant, delayed] = await client.readContract({
        ...contract,
        functionName: "quote",
        args: [asset, to, amount],
      });
      return { instant, delayed };
    },

    /** Seconds until `amount` can leave in one piece, or null if it is larger than a full bucket. */
    async waitTime(asset: Address, amount: bigint): Promise<bigint | null> {
      const { state, config: cfg, now } = await meter(asset);
      return secondsUntilInstant(state, cfg, now, amount);
    },

    /** Unsettled claims opened for `to`. A claim that was redirected to `to` later is not found this way. */
    async openClaims(to: Address, fromBlock: bigint): Promise<Claim[]> {
      const logs = await client.getContractEvents({ ...contract, eventName: "Quarantined", args: { to }, fromBlock });
      const claims = await Promise.all(logs.map((log) => claim(log.args.id!)));
      return claims.filter((c) => c.to === to && (c.status === "pending" || c.status === "held"));
    },

    /** Unsigned call that pays a claim out. Anyone may send it. */
    releaseCall(id: bigint): { to: Address; data: Hex } {
      return { to: address, data: encodeFunctionData({ abi: basiliskAbi, functionName: "release", args: [id] }) };
    },
  };
}
