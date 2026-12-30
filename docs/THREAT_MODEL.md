# Threat model

## What is protected

Tokens that a protocol holds for others and that leave through functions connected to Basilisk. The goal is that a
bug in the protocol cannot be turned into a complete loss before people can react.

## Who might attack, and what they can reach

| Attacker | Worst case | Why it is not worse |
|---|---|---|
| Anyone with a bug in the protocol | One full bucket at once. Within a window two, plus what others deposit meanwhile. After the delay, everything that nobody held | The limit follows the anchor; the excess is in quarantine |
| Anyone with a flash loan | The same | The anchor ignores the deposit, and what it adds to the level ends with the transaction |
| A whale who wants to annoy others | Exits take the delay while the limit is used up | Delayed exits are still paid in full. [What it costs](#using-up-the-limit) |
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

## Using up the limit

All exits share one limit, so somebody can use it up on purpose and leave the delay to everybody else. That is the
cheapest way to cause trouble here.

- **Borrowed money does not work.** A deposit and a withdrawal within one transaction leave the limit as it was.
- **Money of one's own does, for little more than gas.** Deposit as much as the limit, withdraw it in the next
  transaction, and repeat that every hour. Between the rounds the others find less than a twentieth of the limit, and
  the money that does it never has to wait. `test_usingUpTheLimit_costsTheOthersTimeNotMoney` plays this for two days.
- **The others lose time, not tokens.** They wait for the delay and are paid in full. What can be gained is a
  [bet](#exits-and-markets) that the share gets cheaper while exits are slow.

The meter cannot tell this from honest use. A limit per address would not help, because addresses are free. Neither
would counting the deposits of every account separately: a thief could deposit, sell the shares, and keep the right
to leave at once. What is left is to notice it. The watcher names the account that took the most, unless it hides
behind several, and the owner can raise the limit after two days of notice.

## Exits and markets

A delay changes what a share is worth to somebody who wants to sell it. The first three points follow from the
contract. The others are reasoning about people, and no test can prove them.

- **The amount is fixed when the exit starts.** The tokens leave the vault and wait in quarantine. What the vault
  earns or loses after that does not change them. The price of the token can still move, and that risk stays with
  the person who waits.
- **An exit cannot be cancelled** ([why](DESIGN.md#an-exit-cannot-be-cancelled)). Nobody can announce a huge exit to
  scare a market and then take it back.
- **A waiting claim can change hands**, because its recipient can redirect it. Whoever buys one also buys the risk
  that it was a theft and goes back to the vault.
- **A share can trade below its value while the limit is used up.** The discount should stay close to what the wait
  is worth, because whoever buys the share and redeems it is paid in full after the delay, or three days later if
  the guardian holds the claim.
- **That discount is a motive.** Whoever has bet against the share gains when exits get slow. The limit should be
  large enough that an ordinary busy day does not come near it.
- **The instant part goes to whoever comes first**, so a limit that runs low can make people hurry. Being late costs
  time, not money, as long as the protocol itself has no hole.
- **Shares that serve as collateral** take the delay with them. A lender whose liquidators redeem shares has to plan
  for it.

## Known limits

- **Governance attacks and stolen admin keys of the protocol itself** are out of scope. They do not need the exit
  that Basilisk watches.
- **Yield that is not reported** makes the tracked balance too small, so the limit becomes stricter than intended.
  Report it with `onInflow`.
- **Losses inside the protocol** are invisible to the meter. The limit stays sized for the old balance until the owner
  tightens it. The same is true for a contract that was removed and added again.
- **A claim is paid to an address, not to a person.** If a user loses that key during the delay, the money is lost
  like any other. The recipient can redirect an open claim.
- **Within one transaction, deposits and exits cancel out, whoever they belong to.** If a stranger can put your users'
  deposits into a transaction of their own, a thief can take those along on top of the limit. That is possible when
  anyone may process a deposit queue or harvest the yield, with deposits by signature, and in ERC-4337 bundles. Leave
  queues and harvests to a keeper.
- **ERC-4626 compliance.** A guarded vault does not always deliver the full amount in the same transaction. A contract
  that depends on that should call `quote` first.

## Not reviewed by others

No independent audit has taken place. The tests and the mutation check show that the code does what this
document says. They do not show that this document thought of everything.
