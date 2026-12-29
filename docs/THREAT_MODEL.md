# Threat model

## What is protected

Tokens that a protocol holds for others and that leave through functions connected to Basilisk. The goal is that a
bug in the protocol cannot be turned into a complete loss before people can react.

## Who might attack, and what they can reach

| Attacker | Worst case | Why it is not worse |
|---|---|---|
| Anyone with a bug in the protocol | One full bucket at once, two within a window. After the delay, everything that nobody held | The limit follows the anchor; the excess is in quarantine |
| Anyone with a flash loan | The same | The anchor ignores deposits of the same second |
| A whale who wants to annoy others | Exits take the delay while the limit is used up | Delayed exits are still paid in full |
| A stolen guardian key | Every exit is delayed during a freeze, and each claim can take 3 days longer | Freezes end after a day and need a cooldown; a claim can be held once |
| A stolen owner key | Exits take up to 7 days. Limits can be removed after 2 days, unless the guardian cancels. After 10 days it can be both keys | Every step is announced, and 10 days are longer than the longest exit |
| Both keys | Open claims go back to the protocol, and the limits are gone after 2 days | Claims have no third destination |
| A broken or malicious gaze | Every exit of that asset is delayed | Gazes are called with capped gas and cannot revert the exit |
| A malicious token | Its own accounting | Amounts are measured on arrival; other assets are not affected |

## What has to be true

1. The protected contract reports honestly and calls Basilisk on every way out. An exit that is not connected is not
   limited.
2. The protected contract cannot be replaced behind Basilisk's back. If it is upgradeable, the upgrade needs a
   delay at least as long as the one here.
3. The two keys are held by different people on different machines. The contract refuses the same address for both,
   but it cannot know who is behind two addresses.
4. Somebody reacts within the delay. The watcher tells them; it does not act for them.
5. The token has 128-bit amounts, does not rebase, and does not call back into the protocol. Fees on transfer are
   handled. Rebasing tokens need a wrapper.

## Known limits

- **Governance attacks and stolen admin keys of the protocol itself** are out of scope. They do not need the exit
  that Basilisk watches.
- **Yield that is not reported** makes the tracked balance too small, so the limit becomes stricter than intended.
  Report it with `onInflow`.
- **Losses inside the protocol** are invisible to the meter. The limit stays sized for the old balance until the owner
  tightens it. The same is true for a contract that was removed and added again.
- **A claim is paid to an address, not to a person.** If a user loses that key during the delay, the money is lost
  like any other. The recipient can redirect an open claim.
- **Same-second accounting** uses the block timestamp. On chains where several blocks share a timestamp, a round trip
  across those blocks also counts as one.
- **ERC-4626 compliance.** A guarded vault does not always deliver the full amount in the same transaction. A contract
  that depends on that should call `quote` first.

## Not reviewed by others

No independent audit has taken place. The tests and the mutation check show that the code does what this
document says. They do not show that this document thought of everything.
