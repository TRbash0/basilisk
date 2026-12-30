# Basilisk

[![ci](https://github.com/TRbash0/basilisk/actions/workflows/ci.yml/badge.svg)](https://github.com/TRbash0/basilisk/actions/workflows/ci.yml)

**An on-chain exit limiter for DeFi protocols. It never answers "no" to a withdrawal, only "not yet".**

Most protocols that get hacked are emptied in one or two transactions, long before anyone can press a pause
button. Basilisk limits how much value can leave at once. A withdrawal within the limit is instant. Whatever is
above the limit, or looks suspicious, waits in quarantine for a fixed time and is then paid to the same person.
If it was a theft, that time is enough to take the money back.

> **Status:** a research project. It is tested as if it were going to production, but it has not been audited and
> it is not deployed on any network. Do not put real money behind it.

## What it changes

The same accounting bug, used to steal from a vault with 10,000 tokens. The limit is 10% per day and the delay is
one day. Every number comes from [`Attacks.t.sol`](contracts/test/Attacks.t.sol).

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/img/theft-dark.svg">
  <img src="docs/img/theft-light.svg" width="760" alt="Tokens the thief holds after the attack. Without Basilisk all 10,000 at once. With Basilisk 1,000. If nobody reacts, the rest follows after 24 hours.">
</picture>

| | Stolen for good |
|---|---|
| No Basilisk | 10,000 (everything, in one transaction) |
| Basilisk, and the team reacts within a day | 1,000 |
| Basilisk, thief only takes what is instant, for a whole day | 1,858 |
| Basilisk, and nobody reacts | 10,000 (one day later) |

The last row matters. Basilisk buys time. Somebody still has to use it, and that is what the watcher is for.

## See it happen

`npm run demo` plays the whole story on a local throwaway chain, with the real contracts and the real watcher:

```text
1. Mallory creates shares and redeems them for everything in the vault.
   paid at once     1,000
   in quarantine    9,000

2. The watcher sees it and says what to do.
   CRITICAL claim 1: 9,000 (90.0% of the balance) waits for 0x90f7… until 2027-01-17 08:00 UTC; above the limit. Guardian: hold(1)

3. The guardian holds the claim. The owner claws it back.
   in the vault     9,000

4. A month later Mallory tries to collect the claim.
   refused, it is settled

Stolen for good: 1,000 of 10,000. Without Basilisk: all of it.
```

## How an exit works

```mermaid
flowchart LR
    U[withdrawal] --> G{do all gazes<br/>say clear?}
    G -- yes --> L{within<br/>the limit?}
    G -- no --> Q
    L -- yes --> I[paid at once]
    L -- the excess --> Q[quarantine]
    Q -- after the delay --> P[paid to the same recipient]
    Q -- guardian holds, owner claws back --> V[returned to the vault]
```

There are two keys, and neither is trusted much:

- The **guardian**, a bot or a person on call, can only slow things down, and only for a limited time.
- The **owner**, a multisig, can tighten the limits at once. Loosening them takes two days of public notice, and
  replacing the guardian takes ten.
- Taking money back needs both. It can only return to the contract it came from. Nobody can send it elsewhere.

So the longest anyone can be made to wait is ten days: 7 of delay and 3 of hold. That is also why replacing the
guardian takes ten. If one person is about to hold both keys, everybody who leaves in time is paid first.

## What is in here

| Module | Language | What it does |
|---|---|---|
| [`contracts`](contracts/src) | Solidity | The limiter, the quarantine, three gazes, and a guarded ERC-4626 vault as an example |
| [`sdk`](sdk/src) | TypeScript | Predicts what an exit will do, and how long to wait until it is instant |
| [`watcher`](watcher) | Go | Follows the contract, raises alerts, and checks that the contract obeys its own rules |
| [`verify`](verify/src) | TypeScript | Checks that the code on chain is the code in this repository |
| [`crates/meter`](crates/meter/src) | Rust, `no_std` | The limiter for programs that are not on the EVM |
| [`spec`](spec) | Python | The rules in words, a reference model, and the test vectors that all four languages replay |

The limiter exists four times, so it could go wrong in four ways. Every version replays the same 2,430 steps
from [`spec/vectors.json`](spec/vectors.json) and has to agree with the reference model to the last unit.

## Using it in a protocol

```solidity
contract MyVault is ERC4626, BasiliskGuarded {
    function _withdraw(address caller, address to, address owner, uint256 assets, uint256 shares) internal override {
        uint256 instant = _guardOutflow(IERC20(asset()), to, assets); // the rest goes to quarantine
        _burn(owner, shares);
        IERC20(asset()).safeTransfer(to, instant);
    }
}
```

[`GuardedVault.sol`](contracts/src/examples/GuardedVault.sol) is the complete version, with allowances and a
reentrancy guard. On the normal path the guard adds about 30,000 gas to a withdrawal, or 51,000 with one gaze
([measurements](snapshots/GasReport.json)).

A **gaze** is a small contract that answers one question: does this look right? Three are included.
`DriftGaze` watches a number that should not jump, such as a share price. `SolvencyGaze` compares what a protocol
owns with what it owes. `FeedGaze` checks a price feed for age and disagreement. A gaze can only delay. If it
breaks, reverts or burns all its gas, exits become slower and nothing else happens.

## Running it

You need [Foundry](https://getfoundry.sh), Node 22.18 or newer, Go 1.24 and Rust.

```bash
git clone --recurse-submodules https://github.com/TRbash0/basilisk && cd basilisk
forge build && npm ci && npm run build       # once, before the rest
npm run demo                                 # the story above
npm run e2e                                  # the same as a test, with the SDK and the verifier
forge test                                   # contracts
npm test                                     # SDK and verifier
(cd watcher && go test ./...)                # watcher
(cd crates/meter && cargo test)              # Rust crate
```

## How it was tested

- 61 contract tests, among them five invariants over 32,000 random actions by honest users, a thief and two
  key holders who mean no good.
- [31 deliberate bugs](scripts/mutants.py), one at a time. The test suite has to notice each of them.
- The attacks that work against limiters: flash loans, inflating the balance first, splitting, draining slowly,
  and using up the limit so that others have to wait.
- Both stolen-key scenarios, and gazes that revert, loop forever or return a megabyte.

Testing, and checking every claim on this page against the code, changed the design more than once. A stricter limit
only took effect one block later. A stolen owner key could have locked everybody in by removing the vault from the
list, or replaced the guardian in two days. And one safety check did nothing: no test failed without it, because no
situation existed in which it mattered.

## What it does not do

- It protects the exits you connect. If the protocol can be upgraded, whoever controls the upgrade can go around
  it.
- It does not find bugs and does not stop an attack. It limits what the attack can carry away.
- Anyone with enough money can use up the limit, for the price of gas. Others then wait; they lose nothing.
- Delays do not suit every exit. Liquidations, for example, need their own thought.
- Rebasing tokens have to be wrapped first.

[The threat model](docs/THREAT_MODEL.md) goes through this in detail, and [the design notes](docs/DESIGN.md)
explain why it is built this way.

## Earlier work

The idea of rate-limiting exits is not new, and these projects shaped this one:

- [ERC-7265](https://github.com/DeFi-Circuit-Breaker/v1-core) and its reference implementation. There, the first
  withdrawal over the limit locks every later one, for all users, until the admin lifts it or a cooldown ends.
  The admin can also move locked funds to an address of its choice. Its sliding window is a linked list that a
  withdrawal may have to walk; the meter here is two storage slots.
- [Zerem](https://github.com/hananbeer/zerem) releases large transfers over time.
- The token bucket is the same family as the rate limiter in
  [Chainlink CCIP](https://github.com/smartcontractkit/ccip), which rejects what does not fit.

## About

Created by security researcher [Enes Gençoğlu](https://github.com/TRbash0), with the text portion written using Claude Code.
Licensed under the MIT license. If you discover a vulnerability, please [report it](SECURITY.md).
