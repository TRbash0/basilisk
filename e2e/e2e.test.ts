/**
 * All modules together on a throwaway local chain (anvil): deploy, rob the vault, see the alarm, get the money
 * back. No key and no public network is involved; anvil's own accounts sign.
 *
 * Needs: forge build, npm run build, and `forge`, `anvil` and `go` on the PATH (or ~/.foundry/bin).
 */
import assert from "node:assert/strict";
import { execFileSync, spawn, spawnSync, type ChildProcess } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, test } from "node:test";
import { fileURLToPath } from "node:url";
import { createBasilisk, outflow } from "@basilisk/sdk";
import { createTestClient, http, parseEther, publicActions, walletActions, type Address } from "viem";
import { foundry } from "viem/chains";

const root = fileURLToPath(new URL("..", import.meta.url));
const url = "http://127.0.0.1:8549";
const DAY = 86_400;
const e18 = (n: number) => parseEther(String(n));

const chain = createTestClient({ mode: "anvil", chain: foundry, transport: http(url), pollingInterval: 50 })
  .extend(publicActions)
  .extend(walletActions);

const artifactPath = (name: string, file = name) => join(root, `out/${file}.sol/${name}.json`);
const artifact = (name: string, file = name) => JSON.parse(readFileSync(artifactPath(name, file), "utf8"));
const work = mkdtempSync(join(tmpdir(), "basilisk-e2e-"));
const watcher = join(work, process.platform === "win32" ? "watch.exe" : "watch");

let anvil: ChildProcess;
let owner: Address, guardian: Address, alice: Address, mallory: Address;
let token: Address, basilisk: Address, vault: Address;
let sdk: ReturnType<typeof createBasilisk>;

async function deploy(json: any, args: unknown[]): Promise<Address> {
  const hash = await chain.deployContract({ account: owner, abi: json.abi, bytecode: json.bytecode.object, args });
  return (await chain.waitForTransactionReceipt({ hash })).contractAddress!;
}

async function send(account: Address, address: Address, abi: any, functionName: string, args: unknown[] = []) {
  const hash = await chain.writeContract({ account, address, abi, functionName, args, chain: foundry });
  const receipt = await chain.waitForTransactionReceipt({ hash });
  assert.equal(receipt.status, "success", functionName);
}

async function moveTo(timestamp: bigint) {
  await chain.setNextBlockTimestamp({ timestamp });
  await chain.mine({ blocks: 1 });
}
const wait = async (seconds: number) => moveTo((await chain.getBlock()).timestamp + BigInt(seconds));

const balance = (who: Address) =>
  chain.readContract({ address: token, abi: tokenAbi, functionName: "balanceOf", args: [who] }) as Promise<bigint>;

function watch() {
  const run = spawnSync(watcher, ["-rpc", url, "-address", basilisk, "-confirmations", "0", "-once"], { encoding: "utf8" });
  assert.equal(run.stderr, "");
  const alerts = run.stdout.trim().split("\n").map((line) => JSON.parse(line) as { rule: string; severity: string; message: string });
  return { status: run.status, alerts, rules: alerts.map((a) => a.rule) };
}

function verify(...args: string[]) {
  return spawnSync(process.execPath, [join(root, "verify/dist/cli.js"), ...args, "--rpc", url, "--json"], { encoding: "utf8" });
}

const { abi: tokenAbi } = artifact("MockToken", "Mocks");
const { abi } = artifact("Basilisk");
const { abi: vaultAbi } = artifact("LeakyGuardedVault", "Mocks");

before(async () => {
  execFileSync("go", ["build", "-o", watcher, "./cmd/basilisk-watch"], { cwd: join(root, "watcher") });
  const local = join(homedir(), ".foundry/bin", process.platform === "win32" ? "anvil.exe" : "anvil");
  const args = ["--port", "8549", "--timestamp", "1800000000", "--silent"];
  anvil = spawn(existsSync(local) ? local : "anvil", args, { stdio: "ignore" });
  for (let i = 0; ; i++) {
    try {
      [owner, guardian, alice, mallory] = (await chain.getAddresses()) as [Address, Address, Address, Address];
      break;
    } catch (error) {
      if (i === 100) throw error;
      await new Promise((resolve) => setTimeout(resolve, 100));
    }
  }

  token = await deploy(artifact("MockToken", "Mocks"), []);
  basilisk = await deploy(artifact("Basilisk"), [owner, guardian]);
  vault = await deploy(artifact("LeakyGuardedVault", "Mocks"), [token, basilisk]);
  await send(owner, basilisk, abi, "setConfig", [token, { floor: 0n, limitBps: 1_000, window: DAY, delay: DAY }]);
  await send(owner, basilisk, abi, "setProtected", [vault, true]);
  await send(owner, token, tokenAbi, "mint", [alice, e18(10_000)]);
  await send(alice, token, tokenAbi, "approve", [vault, e18(10_000)]);
  await send(alice, vault, vaultAbi, "deposit", [e18(10_000), alice]);
  await wait(DAY);
  await send(owner, basilisk, abi, "seal");
  sdk = createBasilisk(chain as any, basilisk);
});

after(() => {
  anvil?.kill();
  rmSync(work, { recursive: true, force: true });
});

test("the deployed code is the code in this repository", () => {
  const core = verify("artifact", basilisk, artifactPath("Basilisk"));
  assert.equal(core.status, 0, core.stderr);
  assert.equal(JSON.parse(core.stdout).exact, true);

  const guarded = verify("artifact", vault, artifactPath("LeakyGuardedVault", "Mocks"));
  assert.equal(guarded.status, 0, guarded.stderr);
  const values = JSON.parse(guarded.stdout).immutables.map((x: { value: string }) => x.value.slice(-40));
  assert.ok(values.includes(basilisk.slice(2).toLowerCase()), "the vault points at this Basilisk");

  assert.equal(verify("artifact", token, artifactPath("Basilisk")).status, 1);
  assert.equal(verify("artifact", alice, artifactPath("Basilisk")).status, 2);
});

test("the SDK predicts what the contract does", async () => {
  await send(alice, vault, vaultAbi, "withdraw", [e18(1_000), alice, alice]);
  for (const pause of [1, 599, 7_200, 30_000]) {
    await wait(pause);
    const { state, config, now } = await sdk.meter(token);
    for (const amount of [1n, e18(50), e18(450), e18(100_000)]) {
      const expected = outflow(state, config, now, amount);
      const actual = await sdk.quote(token, alice, amount);
      assert.deepEqual(actual, { instant: expected.instant, delayed: expected.delayed });
    }
  }

  const seconds = await sdk.waitTime(token, e18(600));
  assert.ok(seconds !== null && seconds > 1n);
  const { timestamp } = await chain.getBlock();
  await moveTo(timestamp + seconds - 1n);
  assert.notEqual((await sdk.quote(token, alice, e18(600))).delayed, 0n);
  await moveTo(timestamp + seconds);
  assert.equal((await sdk.quote(token, alice, e18(600))).delayed, 0n);
  assert.equal(await sdk.waitTime(token, e18(5_000)), null);
});

test("a robbery: the thief gets the limit, the alarm names the claim, the rest comes back", async () => {
  await wait(DAY);
  await send(mallory, vault, vaultAbi, "leak", [10n ** 36n]);
  await send(mallory, vault, vaultAbi, "redeem", [10n ** 36n, mallory, mallory]);
  assert.equal(await balance(mallory), e18(900)); // a tenth of the 9,000 that were left

  const alarm = watch();
  assert.equal(alarm.status, 3);
  const claim = alarm.alerts.find((a) => a.rule === "delayed-exit");
  assert.ok(claim?.severity === "critical" && claim.message.includes("hold(1)"), claim?.message);
  assert.ok(!alarm.rules.some((r) => r.endsWith("mismatch")), "the watcher and the contract agree");
  assert.equal((await sdk.openClaims(mallory, 0n)).length, 1);

  await send(guardian, basilisk, abi, "hold", [1n]);
  await send(owner, basilisk, abi, "clawback", [1n]);
  await wait(30 * DAY);
  await assert.rejects(send(mallory, basilisk, abi, "release", [1n]));
  assert.deepEqual(await sdk.openClaims(mallory, 0n), []);
  assert.equal((await sdk.claim(1n)).status, "clawedBack");
  assert.equal(await balance(mallory), e18(900));

  const calm = watch();
  assert.ok(calm.rules.includes("clawed-back"));
  assert.ok(!calm.rules.some((r) => r.endsWith("mismatch")));
});
