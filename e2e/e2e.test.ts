/** All modules together on a throwaway local chain: deploy, rob the vault, see the alarm, get the money back. */
import assert from "node:assert/strict";
import { after, before, test } from "node:test";
import { outflow } from "@basilisk/sdk";
import { artifactPath, DAY, e18, start, type Stage } from "./stage.ts";

let s: Stage;
before(async () => {
  s = await start(8549);
});
after(() => s?.stop());

test("the deployed code is the code in this repository", () => {
  const { verify, basilisk, vault, token, alice } = s;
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
  const { send, wait, moveTo, chain, sdk, alice, vault, vaultAbi, token } = s;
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
  const { send, sendTogether, wait, balance, watch, sdk, alice, mallory, guardian, owner } = s;
  const { basilisk, abi, vault, vaultAbi, token, tokenAbi } = s;
  await wait(DAY);
  await send(alice, token, tokenAbi, "approve", [vault, e18(1_000)]);
  await send(mallory, vault, vaultAbi, "leak", [10n ** 36n]);
  await sendTogether( // the thief comes right behind an honest deposit
    [alice, vault, vaultAbi, "deposit", [e18(1_000), alice]],
    [mallory, vault, vaultAbi, "redeem", [10n ** 36n, mallory, mallory]],
  );
  assert.equal(await balance(mallory), e18(900)); // a tenth of the 9,000 that were there before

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
