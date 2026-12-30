# Changelog

## v0.2.0

**Fixed: a thief could take somebody else's deposit along.** An inflow raises the level for a moment, so that a deposit
and a withdrawal in one transaction cancel out. In v0.1.0 that moment lasted until the timestamp changed. A thief who
came right behind an honest deposit of 50,000 in the same block could leave with 51,000, although the limit was 1,000.
Now it ends with the transaction. The rule changed in all four languages (`settle` in the specification), so contracts
and watcher have to be from the same version. A withdrawal costs about 1,100 gas more.

Also:

- The gas report measures a withdrawal after a pause, when the meter has to catch up, and not in the same second.
- The watcher's `limit-nearly-used` alert names the account that got the most within the window.
- The threat model says what it costs to use up the limit, and what a delay does to the market price of a share.
- The design notes explain why an exit cannot be cancelled.

## v0.1.0

The first release. It contains the contracts, the TypeScript SDK, the watcher, the bytecode verifier and the Rust
crate. The attached files are builds of the watcher.

Basilisk is a research project. It is not audited and not deployed on any network.
