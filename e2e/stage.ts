/**
 * A throwaway local chain with a guarded vault on it, shared by the test and the demo. No key and no public
 * network is involved; anvil's own accounts sign.
 *
 * Needs: forge build, npm run build, and `anvil` and `go` on the PATH (or ~/.foundry/bin).
 */
import { execFileSync, spawn, spawnSync, type ChildProcess } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { createBasilisk } from "@basilisk/sdk";
import { createTestClient, http, parseEther, parseGwei, publicActions, walletActions, type Address } from "viem";
import { foundry } from "viem/chains";

const root = fileURLToPath(new URL("..", import.meta.url));
const windows = process.platform === "win32";

export const DAY = 86_400;
export const e18 = (n: number) => parseEther(String(n));

export const artifactPath = (name: string, file = name) => join(root, `out/${file}.sol/${name}.json`);

function artifact(name: string, file = name) {
  const path = artifactPath(name, file);
  if (!existsSync(path)) throw new Error("the contracts are not built yet; run: forge build");
  return JSON.parse(readFileSync(path, "utf8"));
}

export interface Alert {
  rule: string;
  severity: string;
  message: string;
}

/** Vault with 10,000 tokens from alice, limit 10% per day, delay of one day, setup sealed. */
export async function start(port: number) {
  if (!existsSync(join(root, "verify/dist/cli.js"))) throw new Error("run this first: npm run build");
  const url = `http://127.0.0.1:${port}`;
  const chain = createTestClient({ mode: "anvil", chain: foundry, transport: http(url), pollingInterval: 50 })
    .extend(publicActions)
    .extend(walletActions);
  const { abi: tokenAbi } = artifact("MockToken", "Mocks");
  const { abi } = artifact("Basilisk");
  const { abi: vaultAbi } = artifact("LeakyGuardedVault", "Mocks");

  const work = mkdtempSync(join(tmpdir(), "basilisk-e2e-"));
  const watcher = join(work, windows ? "watch.exe" : "watch");
  execFileSync("go", ["build", "-o", watcher, "./cmd/basilisk-watch"], { cwd: join(root, "watcher") });

  const local = join(homedir(), ".foundry/bin", windows ? "anvil.exe" : "anvil");
  const args = ["--port", String(port), "--timestamp", "1800000000", "--silent"];
  const anvil: ChildProcess = spawn(existsSync(local) ? local : "anvil", args, { stdio: "ignore" });
  const stop = () => {
    anvil.kill();
    rmSync(work, { recursive: true, force: true });
  };

  async function send(account: Address, address: Address, abi: any, functionName: string, args: unknown[] = []) {
    const hash = await chain.writeContract({ account, address, abi, functionName, args, chain: foundry });
    const receipt = await chain.waitForTransactionReceipt({ hash });
    if (receipt.status !== "success") throw new Error(`${functionName} was reverted`);
  }
  /** Puts several transactions into one block, in this order. */
  async function sendTogether(...calls: [Address, Address, any, string, unknown[]][]) {
    await chain.setAutomine(false);
    const sent = calls.map(([account, address, abi, functionName, args], i) => {
      const gasPrice = parseGwei(String(10 * (calls.length - i))); // anvil sorts by it
      return chain.writeContract({ account, address, abi, functionName, args, chain: foundry, gasPrice });
    });
    const hashes = await Promise.all(sent);
    await chain.mine({ blocks: 1 });
    await chain.setAutomine(true);
    const receipts = await Promise.all(hashes.map((hash) => chain.waitForTransactionReceipt({ hash })));
    const inOrder = receipts.every((r, i) => r.transactionIndex === i && r.blockHash === receipts[0]!.blockHash);
    if (!inOrder || receipts.some((r) => r.status !== "success")) throw new Error("a transaction was reverted or moved");
  }
  async function moveTo(timestamp: bigint) {
    await chain.setNextBlockTimestamp({ timestamp });
    await chain.mine({ blocks: 1 });
  }
  const wait = async (seconds: number) => moveTo((await chain.getBlock()).timestamp + BigInt(seconds));

  try {
    let accounts: Address[] = [];
    for (let i = 0; accounts.length === 0; i++) {
      accounts = await chain.getAddresses().catch((error: unknown) => {
        if (i === 100) throw error;
        return new Promise<Address[]>((resolve) => setTimeout(resolve, 100, []));
      });
    }
    const [owner, guardian, alice, mallory] = accounts as [Address, Address, Address, Address];
    const deploy = async (json: any, args: unknown[]): Promise<Address> => {
      const hash = await chain.deployContract({ account: owner, abi: json.abi, bytecode: json.bytecode.object, args });
      const receipt = await chain.waitForTransactionReceipt({ hash });
      if (!receipt.contractAddress || receipt.status !== "success") throw new Error("a deployment was reverted");
      return receipt.contractAddress;
    };

    const token = await deploy(artifact("MockToken", "Mocks"), []);
    const basilisk = await deploy(artifact("Basilisk"), [owner, guardian]);
    const vault = await deploy(artifact("LeakyGuardedVault", "Mocks"), [token, basilisk]);
    await send(owner, basilisk, abi, "setConfig", [token, { floor: 0n, limitBps: 1_000, window: DAY, delay: DAY }]);
    await send(owner, basilisk, abi, "setProtected", [vault, true]);
    await send(owner, token, tokenAbi, "mint", [alice, e18(10_000)]);
    await send(alice, token, tokenAbi, "approve", [vault, e18(10_000)]);
    await send(alice, vault, vaultAbi, "deposit", [e18(10_000), alice]);
    await wait(DAY);
    await send(owner, basilisk, abi, "seal");

    return {
      ...{ chain, owner, guardian, alice, mallory, token, basilisk, vault, abi, vaultAbi, tokenAbi },
      ...{ send, sendTogether, wait, moveTo, stop },
      sdk: createBasilisk(chain as any, basilisk),
      balance: (who: Address) =>
        chain.readContract({ address: token, abi: tokenAbi, functionName: "balanceOf", args: [who] }) as Promise<bigint>,
      watch() {
        const run = spawnSync(watcher, ["-rpc", url, "-address", basilisk, "-confirmations", "0", "-once"], { encoding: "utf8" });
        if (run.stderr) throw new Error(run.stderr);
        const alerts = run.stdout.trim().split("\n").map((line) => JSON.parse(line) as Alert);
        return { status: run.status, alerts, rules: alerts.map((a) => a.rule) };
      },
      verify: (...args: string[]) =>
        spawnSync(process.execPath, [join(root, "verify/dist/cli.js"), ...args, "--rpc", url, "--json"], { encoding: "utf8" }),
    };
  } catch (error) {
    stop();
    throw error;
  }
}

export type Stage = Awaited<ReturnType<typeof start>>;
