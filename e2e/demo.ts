/** The story in the README, live: npm run demo */
import { formatEther, type Address } from "viem";
import { DAY, e18, start } from "./stage.ts";

const tokens = (n: bigint) => Number(formatEther(n)).toLocaleString("en-US", { maximumFractionDigits: 0 }).padStart(7);
const say = (line = "") => console.log(line);

const s = await start(8550);
try {
  const { send, wait, balance, watch, sdk, mallory, guardian, owner, basilisk, abi, vault, vaultAbi } = s;
  say("A vault with 10,000 tokens. Limit 10% per day, delay of one day.");
  say("It has a bug: anybody can create shares for nothing.");

  say("\n1. Mallory creates shares and redeems them for everything in the vault.");
  await send(mallory, vault, vaultAbi, "leak", [10n ** 36n]);
  await send(mallory, vault, vaultAbi, "redeem", [10n ** 36n, mallory, mallory]);
  const claim = await sdk.claim(1n);
  say(`   paid at once   ${tokens(await balance(mallory))}`);
  say(`   in quarantine  ${tokens(claim.amount)}`);

  say("\n2. The watcher sees it and says what to do.");
  const alarm = watch().alerts.find((a) => a.severity === "critical");
  if (!alarm) throw new Error("no alarm");
  const short = alarm.message.replace(/0x([0-9a-f]{4})[0-9a-f]{36}/g, "0x$1…").replace(/\b\d{22,}\b/g, (n) => tokens(BigInt(n)).trim());
  say(`   ${alarm.severity.toUpperCase()} ${short}`);

  say("\n3. The guardian holds the claim. The owner claws it back.");
  await send(guardian, basilisk, abi, "hold", [1n]);
  await send(owner, basilisk, abi, "clawback", [1n]);
  say(`   in the vault   ${tokens(await balance(vault))}`);

  say("\n4. A month later Mallory tries to collect the claim.");
  await wait(30 * DAY);
  const refused = await send(mallory, basilisk, abi, "release", [1n]).then(() => false, () => true);
  say(`   ${refused ? "refused, it is settled" : "paid, which should not happen"}`);

  const stolen = await balance(mallory as Address);
  say(`\nStolen for good: ${tokens(stolen).trim()} of 10,000. Without Basilisk: all of it.`);
  if (!refused || stolen !== e18(1_000)) process.exitCode = 1;
} finally {
  s.stop();
}
